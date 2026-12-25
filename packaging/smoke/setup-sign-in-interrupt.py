#!/usr/bin/env python3
"""Run setup in a terminal and press Ctrl-C at each provider's sign-in.

Usage: setup-sign-in-interrupt.py COMMAND [ARG...]

The command runs as the foreground job of a new pseudo-terminal, as it would
from a shell. When a provider's sign-in starts, this writes Ctrl-C to the
terminal, so the terminal interrupts the whole foreground job. Setup must say
it skipped that provider, keep the terminal for its next step and go on to
the Tour Guide welcome. The welcome waits for the user's project and says to
press Ctrl-C to leave setup; this does, and setup must then return. Setup's
output goes to stdout. Exits 0 only when every check passed.
"""

import os
import pty
import re
import select
import signal
import subprocess
import sys
import time

DEADLINE = time.monotonic() + 1200
# The vendors' own sign-in programs (or their npm launchers), as the provider adapters run them.
VENDOR = re.compile(r"(^|/)(claude|codex)(\.js)?$|/@anthropic-ai/claude-code/|/@openai/codex/")
SETUP = "--input-type=module"
# The terminal echoes ^C, so the line may not start with the message.
TOUR_GUIDE = "Open Tightbeam Chat (Tour Guide):"
LEAVE = "Press Ctrl-C to leave setup."
SKIPPED = re.compile(r"Skipped (\S+) because credential onboarding did not complete")

output = bytearray()


def fail(message):
    sys.stdout.flush()
    print(f"\nsign-in interrupt: {message}", file=sys.stderr)
    sys.exit(1)


def processes():
    """(pid, group, terminal's foreground group, args) for every process."""
    rows = subprocess.run(["ps", "-A", "-ww", "-o", "pid=,pgid=,tpgid=,args="],
                          capture_output=True, text=True).stdout
    for row in rows.splitlines():
        parts = row.split(None, 3)
        if len(parts) == 4:
            yield int(parts[0]), int(parts[1]), int(parts[2]), parts[3]


def is_sign_in(args):
    words = args.split()
    return "login" in words and any(VENDOR.search(word) for word in words[:2])


def descendants(root):
    rows = subprocess.run(["ps", "-A", "-o", "pid=,ppid="], capture_output=True, text=True).stdout
    children = {}
    for row in rows.splitlines():
        pid, ppid = map(int, row.split())
        children.setdefault(ppid, []).append(pid)
    found, todo = set(), [root]
    while todo:
        for child in children.get(todo.pop(), []):
            if child not in found:
                found.add(child)
                todo.append(child)
    return found


def pump(fd, seconds):
    """Copy terminal output to stdout for up to `seconds`. False once the terminal closes."""
    end = time.monotonic() + seconds
    while True:
        left = end - time.monotonic()
        if left <= 0:
            return True
        ready, _, _ = select.select([fd], [], [], left)
        if not ready:
            return True
        try:
            chunk = os.read(fd, 65536)
        except OSError:
            return False
        if not chunk:
            return False
        output.extend(chunk)
        sys.stdout.write(chunk.replace(b"\r\n", b"\n").replace(b"\r", b"").decode("utf-8", "replace"))
        sys.stdout.flush()


def text():
    return output.replace(b"\r", b"").decode("utf-8", "replace")


def skipped():
    return SKIPPED.findall(text())


def setup_in_foreground(pid):
    tree = descendants(pid) | {pid}
    return any(p in tree and g == t and SETUP in a for p, g, t, a in processes())


def main():
    if len(sys.argv) < 2:
        fail("usage: setup-sign-in-interrupt.py COMMAND [ARG...]")
    pid, fd = pty.fork()
    if pid == 0:
        os.execvp(sys.argv[1], sys.argv[1:])
    interrupted = []
    left = False
    open_terminal = True
    while open_terminal:
        if time.monotonic() > DEADLINE:
            os.killpg(pid, signal.SIGKILL)
            fail("setup did not finish in time")
        open_terminal = pump(fd, 1)
        if not left and LEAVE in text():
            if not interrupted:
                fail("setup reached the Tour Guide without offering a provider sign-in")
            if not setup_in_foreground(pid):
                fail("at the Tour Guide, setup is not running in the terminal's foreground job")
            print("\nsign-in interrupt: reached the Tour Guide; pressing Ctrl-C to leave setup", file=sys.stderr)
            os.write(fd, b"\x03")
            left = True
            continue
        tree = descendants(pid)
        sign_ins = [row for row in processes() if row[0] in tree and is_sign_in(row[3])]
        if not sign_ins:
            continue
        sign_in, group, foreground, args = sign_ins[0]
        if sign_in in interrupted:
            continue
        # The sign-in must have the terminal: it is in the foreground group.
        if foreground != group:
            fail(f"sign-in {args!r} is not the terminal's foreground job (group {group}, foreground {foreground})")
        before = len(skipped())
        print(f"\nsign-in interrupt: pressing Ctrl-C at {args.split()[0]} sign-in", file=sys.stderr)
        os.write(fd, b"\x03")
        interrupted.append(sign_in)
        while open_terminal and len(skipped()) == before and time.monotonic() < DEADLINE:
            open_terminal = pump(fd, 1)
        if len(skipped()) == before:
            fail("setup did not say it skipped the provider whose sign-in was interrupted")
        # Setup carries on in the foreground with the terminal.
        if open_terminal and not setup_in_foreground(pid):
            fail("after the skip, setup is not running in the terminal's foreground job")
    _, status = os.waitpid(pid, 0)
    code = os.waitstatus_to_exitcode(status)
    if not interrupted:
        fail("no provider sign-in started")
    if TOUR_GUIDE not in text() or not left:
        fail(f"setup exited with status {code} without reaching the Tour Guide welcome")
    # Ctrl-C at the welcome ends the whole foreground job, setup included.
    if code not in (0, 130, -signal.SIGINT):
        fail(f"setup exited with status {code} after leaving the Tour Guide welcome")
    print(f"\nsign-in interrupt: skipped {', '.join(skipped())}; reached the Tour Guide; "
          f"setup returned status {code}", file=sys.stderr)


main()
