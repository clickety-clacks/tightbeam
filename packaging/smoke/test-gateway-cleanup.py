#!/usr/bin/env python3
"""Focused tests for packaged gateway scratch cleanup."""
from contextlib import redirect_stderr
import errno
import io
import importlib.util
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "gateway_smoke", Path(__file__).resolve().parents[1] / "gateway-smoke.py"
)
smoke = importlib.util.module_from_spec(spec)
spec.loader.exec_module(smoke)


class GatewayCleanupTest(unittest.TestCase):
    def test_retries_enotempty_and_removes_late_entry(self):
        with smoke.tempfile.TemporaryDirectory() as parent:
            scratch = smoke.tempfile.TemporaryDirectory(dir=parent)
            root = Path(scratch.name)
            real_cleanup = scratch.cleanup

            def late_write():
                (root / "late-file").touch()
                raise OSError(errno.ENOTEMPTY, "Directory not empty")

            with patch.object(scratch, "cleanup", side_effect=[None]) as cleanup:
                def remove():
                    if cleanup.call_count == 1:
                        late_write()
                    real_cleanup()

                cleanup.side_effect = remove
                with patch.object(smoke.time, "sleep"):
                    smoke.remove_smoke_directory(scratch)
                self.assertEqual(cleanup.call_count, 2)
            self.assertFalse(root.exists())

    def test_persistent_leftover_fails_with_names_and_live_pids(self):
        with smoke.tempfile.TemporaryDirectory() as parent:
            scratch = smoke.tempfile.TemporaryDirectory(dir=parent)
            root = Path(scratch.name)
            (root / "leftover").write_text("private contents")
            error = OSError(errno.ENOTEMPTY, "Directory not empty")
            process = smoke.os.getpid()
            ps = subprocess.CompletedProcess(
                ["ps"], 0,
                f"{process + 1} {process} S helper private-argument\n"
                f"{process + 2} {process + 1} S helper\n"
                f"{process + 3} {process} Z helper\n",
            )
            try:
                with (
                    patch.object(scratch, "cleanup", side_effect=error) as cleanup,
                    patch.object(smoke.time, "monotonic", side_effect=[0, 0, 5]),
                    patch.object(smoke.time, "sleep"),
                    patch.object(smoke, "observe", return_value=ps),
                ):
                    with self.assertRaises(smoke.SmokeError) as failure:
                        smoke.remove_smoke_directory(scratch)
                self.assertEqual(cleanup.call_count, 2)
                diagnostic = str(failure.exception)
                self.assertIn("after 5 seconds", diagnostic)
                self.assertIn("leftover entries: 'leftover'", diagnostic)
                self.assertIn(f"child/scratch PIDs: {process + 1}, {process + 2})", diagnostic)
                self.assertNotIn(scratch.name, diagnostic)
                self.assertNotIn("private", diagnostic)
            finally:
                scratch.cleanup()

    def test_body_failure_survives_persistent_cleanup_error(self):
        stderr = io.StringIO()
        with smoke.tempfile.TemporaryDirectory() as parent:
            scratch = smoke.tempfile.TemporaryDirectory(dir=parent)
            error = OSError(errno.ENOTEMPTY, "Directory not empty")
            body_error = smoke.SmokeError("check failed")
            ps = subprocess.CompletedProcess(["ps"], 0, "")
            try:
                with (
                    patch.object(smoke.tempfile, "TemporaryDirectory", return_value=scratch),
                    patch.object(scratch, "cleanup", side_effect=error),
                    patch.object(smoke.time, "monotonic", side_effect=[0, 5]),
                    patch.object(smoke, "observe", return_value=ps),
                    redirect_stderr(stderr),
                    self.assertRaises(smoke.SmokeError) as failure,
                ):
                    with smoke.smoke_directory() as root:
                        (root / "leftover").touch()
                        raise body_error
                self.assertIs(failure.exception, body_error)
                self.assertIn("cleanup also failed: remove smoke scratch", stderr.getvalue())
                self.assertIn("leftover entries: 'leftover'", stderr.getvalue())
            finally:
                scratch.cleanup()


if __name__ == "__main__":
    unittest.main()
