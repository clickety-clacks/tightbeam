"""Scripted inference outside the agent tree; only a fixed local server is reachable."""

from pathlib import Path
import socket
import subprocess
import sys
import threading
import time

from inside import relay


class ScriptedInference:
    def __init__(self, script, channels, evidence):
        root = Path(__file__).resolve().parents[2]
        self.log = (Path(evidence) / "inference.log").open("wb")
        reserve = socket.socket()
        reserve.bind(("127.0.0.1", 0))
        port = reserve.getsockname()[1]
        reserve.close()
        self.process = subprocess.Popen([
            sys.executable, "-I", str(root / "e2e/fake_model/fake_model.py"),
            "--port", str(port), "--script", str(Path(script).resolve()),
            "--log", str(Path(evidence).resolve() / "model-requests.jsonl")
        ], stdin=subprocess.DEVNULL, stdout=self.log, stderr=subprocess.STDOUT,
            env={"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"})
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.path = Path(channels) / "inference.sock"
        self.listener.bind(str(self.path))
        self.listener.listen()
        self.thread = threading.Thread(target=relay, args=(self.listener,
            lambda: socket.create_connection(("127.0.0.1", port))), daemon=True)
        self.thread.start()
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            if self.process.poll() is not None:
                self.close()
                raise RuntimeError("scripted inference exited at startup")
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                    return
            except OSError:
                time.sleep(0.05)
        self.close()
        raise RuntimeError("scripted inference did not bind")

    def close(self):
        self.listener.close()
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        self.log.close()
        self.path.unlink(missing_ok=True)
