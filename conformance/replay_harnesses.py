#!/usr/bin/env python3
"""Replay pinned Gateway registry bytes to both CLI generations with a negative control."""

import json
import os
import pathlib
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


capture_path, binary, mode, client_generation = sys.argv[1:]
capture_bytes = pathlib.Path(capture_path).read_bytes()
capture = json.loads(capture_bytes)
body = capture_bytes if isinstance(capture, list) else capture["harnessesRaw"].encode()
rows = json.loads(body)
assert rows, "Gateway capture has no harness rows"

names = [row.get("wire_name", row.get("id")) for row in rows]
assert all(isinstance(name, str) and name for name in names), names
provider_ids = [provider["id"] for row in rows for provider in row.get("providers", [])]
if mode == "new":
    assert any("providers" in row for row in rows), "new Gateway capture lacks additive providers"
elif mode == "legacy":
    assert all("providers" not in row and "satellite" not in row for row in rows), rows
else:
    raise SystemExit(f"unknown replay mode: {mode}")

requests = []
malformed_body = b"[{\"id\":"


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        requests.append((self.path, self.headers.get("Authorization")))
        if self.path != "/harnesses" or self.headers.get("Authorization") != "Bearer conformance-cli-token":
            self.send_error(404)
            return
        response = malformed_body if len(requests) == 2 else body
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)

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

        accepted = subprocess.run([binary, "help"], env=env, text=True, capture_output=True, timeout=30)
        if accepted.returncode:
            sys.stderr.write(accepted.stdout + accepted.stderr)
            raise SystemExit(accepted.returncode)
        for name in names:
            assert name in accepted.stdout, f"catalog-dependent help omitted {name!r}: {accepted.stdout}"
        if mode == "new" and client_generation == "new":
            for provider_id in provider_ids:
                assert provider_id in accepted.stdout, f"catalog-dependent help omitted provider {provider_id!r}"
        assert "<registered; run tightbeam doctor>" not in accepted.stdout, "CLI fell back instead of using decoded catalog"
        assert requests == [("/harnesses", "Bearer conformance-cli-token")], requests
        print(f"PASS: {mode} registry decoded into help; harnesses={','.join(names)} providers={','.join(provider_ids) or '(legacy none)'}")

        # The malformed-response negative control starts without a cache from
        # the preceding successful request, so fallback output is observable.
        with tempfile.TemporaryDirectory(prefix="tb-cli-malformed-") as rejected_scratch:
            rejected_env = env.copy()
            rejected_env["TIGHTBEAM_BASE_DIR"] = rejected_scratch
            rejected = subprocess.run([binary, "help"], env=rejected_env, text=True, capture_output=True, timeout=30)
        if rejected.returncode:
            sys.stderr.write(rejected.stdout + rejected.stderr)
            raise SystemExit(rejected.returncode)
        assert "<registered; run tightbeam doctor>" in rejected.stdout, "malformed response did not take documented fallback"
        distinctive_provider_ids = {"local_openai", "opencode_go"} & set(provider_ids)
        assert all(provider_id not in rejected.stdout for provider_id in distinctive_provider_ids), (
            "malformed response leaked captured provider identifiers into fallback"
        )
        assert requests == [
            ("/harnesses", "Bearer conformance-cli-token"),
            ("/harnesses", "Bearer conformance-cli-token"),
        ], requests
        print("PASS: malformed registry negative control produced fallback help without captured catalog values")

finally:
    server.shutdown()
    server.server_close()
    thread.join(timeout=5)
