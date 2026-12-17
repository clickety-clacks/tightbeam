"""Pin primary diagnostic inodes before the packaged gateway rotates them."""
import ctypes
import json
import os
import select
import shutil
import struct
import sys
import time
from pathlib import Path

PRIMARY = "db-gateway-v1.log"
CREATE, MOVED_TO, OVERFLOW = 0x100, 0x80, 0x4000
EVENT = struct.Struct("iIII")


def watch(path):
    libc = ctypes.CDLL(None, use_errno=True)
    fd = libc.inotify_init1(os.O_CLOEXEC | os.O_NONBLOCK)
    if fd == -1:
        raise OSError(ctypes.get_errno(), "inotify_init1")
    if libc.inotify_add_watch(fd, os.fsencode(path), CREATE | MOVED_TO) == -1:
        error = ctypes.get_errno()
        os.close(fd)
        raise OSError(error, "inotify_add_watch")
    return fd


def drain(fd):
    creates = 0
    overflow = False
    while True:
        try:
            data = os.read(fd, 65536)
        except BlockingIOError:
            return creates, overflow
        offset = 0
        while offset < len(data):
            _, mask, _, length = EVENT.unpack_from(data, offset)
            offset += EVENT.size
            name = data[offset : offset + length].rstrip(b"\0")
            offset += length
            if name == PRIMARY.encode() and mask & (CREATE | MOVED_TO):
                creates += 1
            overflow |= bool(mask & OVERFLOW)


def pin(source, pins, seen):
    for name in [PRIMARY, *(f"{PRIMARY}.{index}" for index in range(1, 4))]:
        path = source / name
        link = pins / f"segment-{len(seen):06d}.jsonl"
        try:
            entry = path.stat()
            if (entry.st_dev, entry.st_ino) in seen:
                continue
            os.link(path, link)
        except FileNotFoundError:
            # A rotation may rename this path before link(). The next event
            # lets us find its inode in a numbered slot.
            continue
        linked = link.stat()
        identity = (linked.st_dev, linked.st_ino)
        if identity in seen:
            link.unlink()
        else:
            seen.add(identity)


def capture(root, out):
    start = root / "capture-start"
    stop = root / "capture-stop"
    source = root / "workload/base/diagnostics"
    pins = root / "diagnostic-inodes"
    pins.mkdir()
    seen = set()
    creates = 0
    overflow = False
    armed = False
    error = None

    try:
        while not start.exists() and not stop.exists():
            time.sleep(0.05)
        if not stop.exists():
            fd = watch(source)
            try:
                armed = True
                (root / "capture-ready").touch()
                while not stop.exists():
                    if select.select([fd], [], [], 0.1)[0]:
                        count, lost = drain(fd)
                        creates += count
                        overflow |= lost
                        pin(source, pins, seen)
                count, lost = drain(fd)
                creates += count
                overflow |= lost
                pin(source, pins, seen)
            finally:
                os.close(fd)
    except OSError as exc:
        error = str(exc)

    destination = out / "primary-diagnostics"
    destination.mkdir(exist_ok=True)
    for path in sorted(pins.iterdir()):
        shutil.copyfile(path, destination / path.name)

    (out / "diagnostic-capture.json").write_text(
        json.dumps({
            "armed": armed,
            "stopped": stop.exists(),
            "primary_generations": creates,
            "captured_inodes": len(seen),
            "event_overflow": overflow,
            "error": error,
        }, indent=2) + "\n",
        encoding="utf-8",
    )
    return int(error is not None)


if __name__ == "__main__":
    sys.exit(capture(Path(os.environ["PERF_RUN_ROOT"]), Path(sys.argv[1])))
