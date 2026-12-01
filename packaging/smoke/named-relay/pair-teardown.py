"""Read back the stopped stock pair's Linux process groups and TCP listeners."""

import os
from pathlib import Path
import sys
import time

STAGE = "start"


def processes_absent(root, groups):
    """Return (absent, denied_optional_reads).

    Process-group membership is required evidence: any failure to read a
    process's stat propagates and leaves teardown unverified. Only the optional
    cwd/exe ownership hint of a same-user process already known to be outside
    every pair process group may be denied; such denials are counted.
    """
    global STAGE
    denied = 0
    for proc in Path("/proc").iterdir():
        if not proc.name.isdecimal():
            continue
        STAGE = "process-group"
        try:
            fields = (proc / "stat").read_text().rsplit(") ", 1)[1].split()
            owner = proc.stat().st_uid
        except (FileNotFoundError, ProcessLookupError):
            continue  # vanished processes are absent
        if int(fields[2]) in groups:
            return False, denied
        if owner != os.getuid() or fields[0] == "Z":
            continue
        STAGE = "process-path"
        for name in ("cwd", "exe"):
            try:
                path = os.readlink(proc / name).removesuffix(" (deleted)")
            except (FileNotFoundError, ProcessLookupError):
                break  # kernel threads have no cwd/exe; vanished processes are absent
            except PermissionError:
                denied += 1  # outside the pair's groups, checked above
                continue
            if Path(path).is_relative_to(root):
                return False, denied
    return True, denied


def listeners_absent(ports):
    global STAGE
    STAGE = "listeners"
    for family in ("tcp", "tcp6"):
        table = Path("/proc/net") / family
        if family == "tcp6" and not table.exists():
            continue
        for line in table.read_text().splitlines()[1:]:
            fields = line.split()
            if fields[3] == "0A" and int(fields[1].rsplit(":", 1)[1], 16) in ports:
                return False
    return True


def main(root):
    global STAGE
    STAGE = "targets"
    targets = {"group": set(), "port": set()}
    for line in (root / "cleanup-targets").read_text(encoding="ascii").splitlines():
        kind, value = line.split()
        targets[kind].add(int(value))
    deadline = time.monotonic() + 5
    while True:
        processes, denied = processes_absent(root, targets["group"])
        listeners = listeners_absent(targets["port"])
        if (processes and listeners) or time.monotonic() >= deadline:
            break
        time.sleep(0.1)
    print(
        "PAIR_TEARDOWN "
        f"processes={'absent' if processes else 'remaining'} "
        f"listeners={'absent' if listeners else 'remaining'} "
        f"groups_checked={len(targets['group'])} ports_checked={len(targets['port'])}"
    )
    print(f"PAIR_TEARDOWN_SCOPE denied_optional_path_reads={denied} scope=same-user-outside-pair-groups")
    return 0 if processes and listeners else 1


if __name__ == "__main__":
    try:
        status = main(Path(sys.argv[1]))
    except (OSError, ValueError, KeyError, IndexError) as exc:
        # Exception type and stage only; no message, path or value.
        print(f"PAIR_TEARDOWN processes=unverified listeners=unverified error={type(exc).__name__} stage={STAGE}")
        status = 1
    sys.exit(status)
