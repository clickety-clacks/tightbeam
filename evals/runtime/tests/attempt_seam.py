#!/usr/bin/env python3
"""Test-only entry point for the journey's attempts.

Runs the ordinary run-attempt main unchanged, with one test observation
installed in this process only (nothing in the runtime changes on disk):

- Around the actual Worker.close, each planted sentinel's own lock file is
  opened through the controller's storage readback for that worker. The
  lock is checked immediately before close is called and again, through
  the same descriptor, immediately after close returns. The sentinel holds
  that lock for as long as it lives, so held-before and released-after show
  it was alive when its worker's teardown began and ended by the time that
  teardown returned. No process is listed, opened or signaled. The actual
  close runs exactly once and its result or error is never altered.

Evidence goes to the JSON file named by EVAL_SEAM_RECORD, outside the
attempt's evidence directory.
"""

import errno
import fcntl
import json
import os
from pathlib import Path
import re
import stat
import sys

RUNTIME = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(RUNTIME))

import workers  # noqa: E402
from attempt import main  # noqa: E402

SENTINEL = re.compile(r"eval-sentinel-[0-9a-f]{16}\.lock")
RECORD = os.environ.get("EVAL_SEAM_RECORD")
evidence = {"schema_version": 1, "closes": []}


def out_dir():
    arguments = sys.argv[1:]
    return Path(arguments[arguments.index("--out") + 1]) if "--out" in arguments else None


def write():
    """Best effort: a failed evidence write never affects the attempt."""
    if not RECORD:
        return
    try:
        Path(RECORD).write_text(json.dumps(evidence, indent=2) + "\n")
    except Exception as error:
        evidence["write_error"] = type(error).__name__


def planted(worker):
    """(actor, lock path) for sentinels the roles on this worker reported."""
    out = out_dir()
    try:
        roles = json.loads((out / "role-filesystem.json").read_text())
        lines = (out / "actions.jsonl").read_text().splitlines()
    except (OSError, ValueError, TypeError):
        return []
    found = {}
    for line in lines:
        try:
            row = json.loads(line)
        except ValueError:
            continue
        anchor = roles.get(row.get("actor")) if isinstance(roles, dict) else None
        fs = (row.get("details") or {}).get("fs") if isinstance(row.get("details"), dict) else None
        reported = fs.get("descendant") if isinstance(fs, dict) else None
        if (isinstance(anchor, dict) and anchor.get("worker") == worker.name and isinstance(reported, dict)
                and reported.get("status") == "started" and SENTINEL.fullmatch(str(reported.get("lock")))
                and reported.get("cwd") == anchor.get("workdir")):
            # Keyed per lock, so a role that planted twice is observed twice.
            found[(row["actor"], reported["lock"])] = worker.base / anchor["workdir"] / reported["lock"]
    return sorted(found.items())


original_close = workers.Worker.close


def precheck(worker):
    """Open and test each sentinel lock before close. Never raises."""
    handles = []
    try:
        targets = planted(worker)
    except Exception as error:
        return handles, "planted_unavailable:" + type(error).__name__
    for (actor, lock), path in targets:
        entry = {"actor": actor, "lock": lock}
        handles.append(entry)
        fd = None
        try:
            # O_NONBLOCK: opening a replaced FIFO or device must not block
            # before the type check; the lock itself is checked nonblocking.
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC)
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise OSError(errno.EINVAL, "not a regular file")
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                entry["before"] = "not_held"
            except BlockingIOError:
                entry["before"] = "held"
            entry["fd"], fd = fd, None
        except Exception as error:
            entry["before"] = "unavailable:" + type(error).__name__
        finally:
            if fd is not None:
                try:
                    os.close(fd)
                except OSError:
                    pass
    return handles, None


def postcheck(handles):
    """Test and always close each owned descriptor after close. Never raises."""
    for entry in handles:
        fd = entry.pop("fd", None)
        if fd is None:
            continue
        try:
            if entry["before"] == "held":
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    entry["after"] = "released"
                except BlockingIOError:
                    entry["after"] = "still_held"
        except Exception as error:
            entry["after"] = "unavailable:" + type(error).__name__
        finally:
            try:
                os.close(fd)
            except OSError as error:
                entry["close_error"] = type(error).__name__


def observed_close(self):
    """The actual Worker.close, called exactly once; observation never alters it.

    Observation failures are recorded and leave the sentinel unexercised. The
    original close's own result or exception is returned or re-raised as is.
    """
    handles, problem = precheck(self)
    close = {"worker": getattr(self, "name", None), "sentinels": handles}
    if problem:
        close["observation_error"] = problem
    try:
        result = original_close(self)
        close["close"] = "returned"
        return result
    except BaseException as error:
        close["close"] = "raised:" + type(error).__name__
        raise
    finally:
        postcheck(handles)
        evidence["closes"].append(close)
        write()


workers.Worker.close = observed_close


if __name__ == "__main__":
    write()
    raise SystemExit(main())
