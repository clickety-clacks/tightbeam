"""Controller transport to a disposable gateway, using its ordinary CLI."""

import http.client
import json
import os
from pathlib import Path
import socket
import subprocess
import threading
import time

from inside import pump


class GatewayCommandFailure(RuntimeError):
    def __init__(self, message, status=None):
        super().__init__(message)
        self.status = status


class LocalGateway:
    def __init__(self, guest, package, evidence):
        self.guest = guest
        self.cli = str(Path(package).resolve() / "bin/tightbeam")
        self.evidence = Path(evidence)
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen()
        self.port = self.listener.getsockname()[1]
        self.stopped = False
        self.owner = None
        self.calls = []
        self.call_lock = threading.Lock()
        threading.Thread(target=self._relay, daemon=True).start()

    def _relay(self):
        while not self.stopped:
            try:
                client, _ = self.listener.accept()
            except OSError:
                return
            upstream = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            try:
                upstream.connect(str(self.guest.channels / "gateway.sock"))
            except OSError:
                client.close()
                upstream.close()
                continue
            threading.Thread(target=pump, args=(client, upstream), daemon=True).start()
            threading.Thread(target=pump, args=(upstream, client), daemon=True).start()

    def http(self, method, path, body=None, authenticated=False, timeout=None):
        budget = 30 if authenticated else 5
        if timeout is not None:
            budget = min(budget, timeout)
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=budget)
        try:
            headers = {"Content-Type": "application/json"}
            if authenticated:
                headers.update({"Authorization": "Bearer " + self.guest.cli_token,
                                "x-tightbeam-cli-version": "0.1.18"})
            conn.request(method, path, None if body is None else json.dumps(body),
                         headers)
            response = conn.getresponse()
            value = json.loads(response.read())
            if response.status != 200:
                raise RuntimeError(f"gateway {path}: HTTP {response.status}")
            return value
        finally:
            conn.close()

    def ready(self, seconds):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            self.guest.witness.bind(self.guest.process)
            if self.guest.process.poll() is not None:
                raise RuntimeError("isolated gateway exited during boot; see gateway.log")
            try:
                value = self.http("GET", "/version")
                self.guest.witness.bind(self.guest.process)
                return value
            except (OSError, ValueError, http.client.HTTPException):
                # External process startup has no ready notification before HTTP binds.
                time.sleep(0.1)
        raise RuntimeError("isolated gateway did not become ready")

    def pair(self):
        response = self.http("POST", "/api/setup/device", {
            "deviceId": "eval-controller", "claimedName": "Evaluator",
            "deviceInfo": {"platform": "eval", "model": "local"}
        })
        self.owner = response["userId"]
        return self.owner

    def register_worker(self, name):
        # The native registration command used by the assimilation CLI. Worker
        # package/adapters are already prepared; no installer or remote lookup.
        value = self.http("POST", "/agent/dispatch", {
            "asUser": self.owner, "verb": "register-host", "params": {
                "name": name, "ssh": name, "baseDir": "/work/base",
                "cliBin": "/opt/package/bin", "adapterBinDir": "/work/base/adapters/node_modules/.bin"}},
            authenticated=True)
        return value["result"]

    def environment(self):
        return {"PATH": "/usr/bin:/bin", "LANG": "C.UTF-8",
               "HOME": str(self.evidence), "TIGHTBEAM_URL": f"http://127.0.0.1:{self.port}",
               "TIGHTBEAM_TOKEN": self.guest.cli_token}
    def command(self, args, actor_session=None):
        env = self.environment()
        if actor_session:
            # An org credential with --as is not a session credential. Do not
            # attribute a controller command to an agent by changing a label.
            raise ValueError("agent commands must arrive with their actual session credential")
        args = list(args)
        if not any(flag in args for flag in ("--as", "--as-user", "--as-process")):
            if self.owner is None:
                raise ValueError("controller must pair before issuing an attributed command")
            args += ["--as-user", self.owner]
        result = subprocess.run([self.cli, *args], env=env, cwd=self.evidence,
                                capture_output=True, text=True, timeout=30)
        receipt = {"argv": args, "exit_code": result.returncode,
                   "stdout": result.stdout, "stderr": result.stderr}
        with self.call_lock:
            self.calls.append(receipt)
            (self.evidence / "gateway-commands.json").write_text(json.dumps(self.calls, indent=2))
        if result.returncode:
            try:
                status = json.loads(result.stderr.strip().splitlines()[-1]).get("httpStatus")
            except (ValueError, IndexError, AttributeError):
                status = None
            raise GatewayCommandFailure("local gateway command refused: " + result.stderr.strip(), status)
        return json.loads(result.stdout)

    def close(self):
        self.stopped = True
        self.listener.close()
