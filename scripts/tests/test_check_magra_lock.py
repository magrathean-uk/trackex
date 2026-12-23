import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "check-magra-lock.py"
KIT = "magra/app/MagraUI/Sources/MagraUI/Tokens.swift"


class MagraLockTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.kit = self.root / KIT
        self.kit.parent.mkdir(parents=True)
        self.kit.write_text("let space = 4\n")
        digest = hashlib.sha256(self.kit.read_bytes()).hexdigest()
        lock = {"files": [{"to": KIT, "sha256": "of the kit's own file", "installed_sha256": digest}]}
        (self.root / "magra.lock").write_text(json.dumps(lock))

    def run_check(self):
        result = subprocess.run([sys.executable, "-I", str(SCRIPT), str(self.root)], capture_output=True, text=True)
        return result.returncode, result.stdout + result.stderr

    def test_untouched_copies_pass(self):
        self.assertEqual(self.run_check(), (0, "magra: 1 files match magra.lock\n"))

    def test_an_edited_a_removed_and_an_added_source_each_fail(self):
        self.kit.write_text("let space = 5\n")
        code, out = self.run_check()
        self.assertEqual((code, f"{KIT}: differs" in out), (1, True), out)
        self.kit.unlink()
        code, out = self.run_check()
        self.assertEqual((code, f"{KIT}: missing" in out), (1, True), out)
        self.setUp()
        (self.kit.parent / "Extra.swift").write_text("let extra = 1\n")
        code, out = self.run_check()
        self.assertEqual((code, "Extra.swift: not in magra.lock" in out), (1, True), out)


if __name__ == "__main__":
    unittest.main()
