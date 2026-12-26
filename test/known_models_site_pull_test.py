#!/usr/bin/env python3
"""End-to-end check of the known-model site pull script against a local HTTP server."""

import functools
import http.server
import json
import os
import pathlib
import subprocess
import tempfile
import threading
import unittest
import urllib.request

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "packaging/known-models-site-pull/pull.sh"


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *args):
        pass


class SitePullTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        root = pathlib.Path(self._tmp.name)
        self.served = root / "site"
        self.served.mkdir()
        self.dest = self.served / "v1.json"
        self.remote = root / "remote"
        self.remote.mkdir()
        handler = functools.partial(Quiet, directory=str(root))
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self._tmp.cleanup)
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def pull(self, name="known-models-v1.json"):
        env = dict(
            os.environ,
            KNOWN_MODELS_URL=f"http://127.0.0.1:{self.server.server_port}/remote/{name}",
            KNOWN_MODELS_DESTINATION=str(self.dest),
            KNOWN_MODELS_OWNER=f"{os.getuid()}:{os.getgid()}",
        )
        return subprocess.run(["bash", str(SCRIPT)], env=env, capture_output=True, text=True)

    def publish(self, text):
        (self.remote / "known-models-v1.json").write_text(text)

    def leftovers(self):
        return sorted(p.name for p in self.served.iterdir())

    def test_pull_cases(self):
        old = '{"version": 1, "harnesses": {"old": {}}}\n'
        new = '{"version": 1, "harnesses": {"new": {}}}\n'
        self.dest.write_text(old)

        # A good file replaces the served one, with mode 0644 and nothing left beside it.
        self.publish(new)
        result = self.pull()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.dest.read_text(), new)
        self.assertEqual(self.dest.stat().st_mode & 0o777, 0o644)
        self.assertEqual(self.leftovers(), ["v1.json"])

        # Fetch the installed bytes through the site's HTTP endpoint.
        site_url = f"http://127.0.0.1:{self.server.server_port}/site/v1.json"
        with urllib.request.urlopen(site_url, timeout=5) as response:
            self.assertEqual(response.read(), new.encode("utf-8"))

        # An identical file leaves the served file alone.
        before = self.dest.stat().st_ino
        result = self.pull()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("already current", result.stdout)
        self.assertEqual(self.dest.stat().st_ino, before)
        self.assertEqual(self.leftovers(), ["v1.json"])

        # A 404 (latest release has no asset yet) leaves it untouched.
        result = self.pull("missing.json")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("HTTP 404", result.stdout)
        self.assertEqual(self.dest.read_text(), new)
        self.assertEqual(self.leftovers(), ["v1.json"])

        # Invalid JSON, a non-object and the wrong version leave it untouched.
        for bad in ("not json", "[1]", json.dumps({"version": 2})):
            self.publish(bad)
            result = self.pull()
            self.assertNotEqual(result.returncode, 0, bad)
            self.assertIn("not a JSON object with version 1", result.stdout)
            self.assertEqual(self.dest.read_text(), new)
            self.assertEqual(self.leftovers(), ["v1.json"])

        # An unreachable server leaves it untouched.
        self.server.shutdown()
        self.server.server_close()
        result = self.pull()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("download failed", result.stdout)
        self.assertEqual(self.dest.read_text(), new)


if __name__ == "__main__":
    unittest.main()
