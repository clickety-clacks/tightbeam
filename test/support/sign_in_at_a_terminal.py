"""Run a command on a terminal, as an operator at a keyboard would.

usage: sign_in_at_a_terminal.py <text to wait for> <keys to type> <command...>
Types the keys once the text is on screen, then waits for the command to end.
Prints one JSON line: whether the text appeared, the exit code (null when the
command outlived the wait and was killed) and everything on the screen.
"""
import json
import os
import pty
import select
import signal
import sys
import time

awaited, keys, command = sys.argv[1].encode(), os.fsencode(sys.argv[2]), sys.argv[3:]
pid, screen = pty.fork()
if pid == 0:
    os.execvp(command[0], command)

shown, typed, status = b"", False, None
deadline = time.monotonic() + 60
while status is None and time.monotonic() < deadline:
    if select.select([screen], [], [], 0.05)[0]:
        try:
            shown += os.read(screen, 65536)
        except OSError:  # the last process on the terminal is gone
            pass
    if not typed and awaited in shown:
        os.write(screen, keys)
        typed, deadline = True, time.monotonic() + 15
    ended, code = os.waitpid(pid, os.WNOHANG)
    if ended:
        status = os.waitstatus_to_exitcode(code)
if status is None:
    os.kill(pid, signal.SIGTERM)
    os.waitpid(pid, 0)
print(json.dumps({"appeared": typed, "exit": status, "screen": shown.decode(errors="replace")}))
