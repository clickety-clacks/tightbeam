"""Read back the stopped stock pair's Linux process groups and TCP listeners."""

import os
from pathlib import Path
import sys
import time


def processes_absent(root, groups):
    for proc in Path("/proc").iterdir():
        if not proc.name.isdecimal():
            continue
        try:
            fields = (proc / "stat").read_text().rsplit(") ", 1)[1].split()
            if int(fields[2]) in groups:
                return False
            if proc.stat().st_uid != os.getuid() or fields[0] == "Z":
                continue
            for name in ("cwd", "exe"):
                path = os.readlink(proc / name).removesuffix(" (deleted)")
                if Path(path).is_relative_to(root):
                    return False
        except (FileNotFoundError, ProcessLookupError):
            # Kernel threads have no cwd/exe and vanished processes are absent.
            continue
    return True


def listeners_absent(ports):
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
    targets = {"group": set(), "port": set()}
    for line in (root / "cleanup-targets").read_text(encoding="ascii").splitlines():
        kind, value = line.split()
        targets[kind].add(int(value))
    deadline = time.monotonic() + 5
    while True:
        processes = processes_absent(root, targets["group"])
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
    return 0 if processes and listeners else 1


if __name__ == "__main__":
    try:
        status = main(Path(sys.argv[1]))
    except (OSError, ValueError, KeyError, IndexError):
        print("PAIR_TEARDOWN processes=unverified listeners=unverified")
        status = 1
    sys.exit(status)
