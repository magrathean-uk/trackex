import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
CHECK = os.path.join(HERE, "check.py")
NOTICE = "Donor | Licence | Use\nacme/lib | MIT | copied\nacme/mpl | MPL-2.0 | copied\n"
MPL = "// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0\n"


def run(files):
    with tempfile.TemporaryDirectory() as root:
        files = dict(files, NOTICE=NOTICE)
        for name, text in files.items():
            path = os.path.join(root, name)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="utf-8") as f:
                f.write(text)
        return subprocess.run([sys.executable, CHECK, root], capture_output=True, text=True)


class ProvenanceTests(unittest.TestCase):
    def test_listed_donor_passes(self):
        self.assertEqual(run({"a.swift": "// Source: acme/lib Foo.swift\n"}).returncode, 0)

    def test_unlisted_donor_fails(self):
        r = run({"a.swift": "// Source: ghost/repo Foo.swift\n"})
        self.assertEqual(r.returncode, 1)
        self.assertIn("ghost/repo", r.stderr)

    def test_mpl_without_header_fails(self):
        r = run({"a.swift": "// Source: acme/mpl X.swift\n"})
        self.assertEqual(r.returncode, 1)
        self.assertIn("MPL-2.0 header missing", r.stderr)

    def test_mpl_with_header_passes(self):
        self.assertEqual(run({"a.swift": "// Source: acme/mpl X.swift\n" + MPL}).returncode, 0)

    def test_no_source_header_passes(self):
        self.assertEqual(run({"a.rs": "fn main() {}\n"}).returncode, 0)


if __name__ == "__main__":
    unittest.main()
