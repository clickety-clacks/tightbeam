"""Use ordinary session-connect notifications to trigger delivery readbacks."""

import json
import subprocess
import threading
import time


class SessionWatch:
    def __init__(self, gateway, session):
        self.condition = threading.Condition()
        self.generation = 0
        self.failure = None
        self.process = subprocess.Popen([
            gateway.cli, "session-connect", "--session", session, "--as-user", gateway.owner
        ], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            text=True, env=gateway.environment(), cwd=gateway.evidence)
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()

    def _read(self):
        try:
            for line in self.process.stdout:
                frame = json.loads(line)
                if frame.get("type") in ("event", "snapshot.end", "ready", "fatal"):
                    with self.condition:
                        self.generation += 1
                        if frame["type"] == "fatal":
                            self.failure = "gateway session connection failed"
                        self.condition.notify_all()
        except Exception as error:
            self.failure = str(error)
        finally:
            with self.condition:
                self.failure = self.failure or "gateway session connection ended"
                self.condition.notify_all()

    def until(self, readback, seconds=25):
        deadline = time.monotonic() + seconds
        while True:
            with self.condition:
                generation = self.generation
                if self.failure:
                    raise RuntimeError(self.failure)
            value = readback()
            if value is not None:
                return value
            with self.condition:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise RuntimeError("gateway delivery readback deadline")
                if self.generation == generation and not self.failure:
                    self.condition.wait(remaining)

    def close(self):
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        self.reader.join(timeout=5)
        self.process.stdin.close()
        self.process.stdout.close()
