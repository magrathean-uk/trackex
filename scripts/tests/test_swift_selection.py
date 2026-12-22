import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class SwiftSelectionTests(unittest.TestCase):
    def run_wrapper(self, *arguments, output="", status=0):
        with tempfile.TemporaryDirectory() as work:
            stub = Path(work, "swift")
            stub.write_text('#!/bin/sh\necho "$OUTPUT" >&2\nexit "$STATUS"\n')
            stub.chmod(0o700)
            env = dict(os.environ, CLEAN_DEV_BUILDS=work, OUTPUT=output, STATUS=str(status),
                       PATH=work + os.pathsep + os.environ["PATH"])
            wrapper = Path(__file__).resolve().parents[1] / "swift-test.sh"
            return subprocess.run([wrapper, *arguments], env=env, capture_output=True, text=True)

    def test_requires_a_real_result(self):
        for output in ("", "Test run with 0 tests passed after 0.1 seconds.",
                       "Test skipped.\nTest run with 1 test passed after 0.1 seconds."):
            self.assertNotEqual(self.run_wrapper("TrackexCoreTests", output=output).returncode, 0)

    def test_preserves_result_and_swift_failure(self):
        line = "✔ Test someCase() passed after 0.002 seconds."
        for status in (0, 1):
            result = self.run_wrapper("--filter", "someCase", output=line, status=status)
            self.assertEqual(result.returncode, status)
            self.assertIn(line, result.stdout)

    def test_rejects_empty_or_duplicate_filters_before_running_swift(self):
        for args in (("--filter", ""), ("--filter", "a", "--filter", "b")):
            result = self.run_wrapper(*args, output="Test other() passed after 1 second.")
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("other()", result.stdout)
