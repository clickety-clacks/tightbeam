"""Use ordinary session-connect notifications to trigger delivery readbacks."""

import json
from copy import deepcopy
import subprocess
import threading
import time


class SessionWatch:
    def __init__(self, gateway, session, on_event=None, callback_progress=False):
        self.condition = threading.Condition()
        self.generation = 0
        self.pending_callbacks = 0
        self.failure = None
        self.on_event = on_event
        self.callback_progress = callback_progress
        self.snapshot = None
        self.building_snapshot = None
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
                callback = frame.get("type") == "event" and self.on_event is not None
                with self.condition:
                    # Receipt precedes callback processing. A callback may wait
                    # on the world lock; exhaustion must see that pending work.
                    if frame.get("type") in ("event", "snapshot.end", "ready", "fatal"):
                        self.generation += 1
                        if frame["type"] == "fatal":
                            self.failure = "gateway session connection failed"
                        if callback:
                            self.pending_callbacks += 1
                        self.condition.notify_all()
                    if frame.get("type") == "snapshot.begin":
                        self.building_snapshot = {"generation": frame["generation"], "cycle": frame["snapshotCycle"],
                                                  "sessions": [], "wakes": [], "turns": []}
                    elif frame.get("type") == "snapshot.item" and self.building_snapshot is not None:
                        if frame["resource"] in ("sessions", "wakes", "turns"):
                            self.building_snapshot[frame["resource"]].append(frame["item"])
                    elif frame.get("type") == "snapshot.aborted":
                        self.building_snapshot = None
                    elif frame.get("type") == "snapshot.end" and self.building_snapshot is not None:
                        if (frame["generation"] != self.building_snapshot["generation"]
                                or frame["snapshotCycle"] != self.building_snapshot["cycle"]):
                            raise RuntimeError("session snapshot generation mismatch")
                        self.snapshot = self.building_snapshot
                        self.building_snapshot = None
                        self.condition.notify_all()
                if callback:
                    try:
                        self.on_event(frame["event"])
                    finally:
                        with self.condition:
                            self.pending_callbacks -= 1
                            # Scoped native acknowledgement reads callback-owned
                            # state. Publish completion as a generation change so
                            # until() cannot miss it between readback and wait.
                            if self.callback_progress:
                                self.generation += 1
                            self.condition.notify_all()
        except Exception as error:
            with self.condition:
                self.failure = str(error)
        finally:
            with self.condition:
                self.generation += 1
                self.failure = self.failure or "gateway session connection ended"
                self.condition.notify_all()

    def initial_snapshot(self, seconds=30):
        deadline = time.monotonic() + seconds
        with self.condition:
            while self.snapshot is None and self.failure is None:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise RuntimeError("session snapshot readback deadline")
                self.condition.wait(remaining)
            if self.failure:
                raise RuntimeError(self.failure)
            return deepcopy(self.snapshot)

    def until(self, readback, seconds=None):
        deadline = None if seconds is None else time.monotonic() + seconds
        while True:
            with self.condition:
                generation = self.generation
                if self.failure:
                    raise RuntimeError(self.failure)
            value = readback()
            if value is not None:
                return value
            with self.condition:
                remaining = None if deadline is None else deadline - time.monotonic()
                if remaining is not None and remaining <= 0:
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
