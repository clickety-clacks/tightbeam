#!/usr/bin/env python3
"""Replay the exact registry bytes captured from the pinned Gateway to a CLI."""

import json
import os
import pathlib
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


capture_path, binary = sys.argv[1:]
capture = json.loads(pathlib.Path(capture_path).read_text())
body = capture["harnessesRaw"].encode()
rows = json.loads(body)
assert rows and any("providers" in row for row in rows), "Gateway capture lacks additive providers"
requests = []


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        requests.append((self.path, self.headers.get("Authorization")))
        if self.path != "/harnesses" or self.headers.get("Authorization") != "Bearer conformance-cli-token":
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_args):
        pass


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
thread = threading.Thread(target=server.serve_forever, daemon=True)
thread.start()
try:
    with tempfile.TemporaryDirectory(prefix="tb-cli-capture-") as scratch:
        env = os.environ.copy()
        env.update(
            TIGHTBEAM_URL=f"http://127.0.0.1:{server.server_port}",
            TIGHTBEAM_TOKEN="conformance-cli-token",
            TIGHTBEAM_BASE_DIR=scratch,
        )
        result = subprocess.run([binary, "help"], env=env, text=True, capture_output=True, timeout=30)
        if result.returncode:
            sys.stderr.write(result.stdout)
            sys.stderr.write(result.stderr)
            raise SystemExit(result.returncode)
        assert requests == [("/harnesses", "Bearer conformance-cli-token")], requests
        assert result.stdout.strip(), "CLI help output was empty"
        print("PASS: CLI accepted captured authenticated GET /harnesses response")
        print(f"PASS: additive providers rows present={sum('providers' in row for row in rows)}")
        print(f"Observed satellite field rows={sum('satellite' in row for row in rows)}; satellite:false refusal is covered by the CLI synthetic-response test")
finally:
    server.shutdown()
    server.server_close()
    thread.join(timeout=5)
