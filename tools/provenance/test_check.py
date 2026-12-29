import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
CHECK = os.path.join(HERE, "check.py")
NOTICE = "Donor | Licence | Use\nacme/lib | MIT | copied\nacme/mpl | MPL-2.0 | copied\n"
MPL = "// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0\n"


def run(files, notice=NOTICE):
    with tempfile.TemporaryDirectory() as root:
        files = dict(files, NOTICE=notice)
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

    def test_empty_donor_licence_fails(self):
        result = run({"a.swift": "// Source: acme/mpl X.swift\n"}, NOTICE.replace("MPL-2.0", ""))
        self.assertEqual(result.returncode, 1)
        self.assertIn("no licence", result.stderr)

    def test_debian_source_field_is_not_a_donor(self):
        upstream = "Source: https://example.invalid/project\n"
        marker = "Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/\n"
        self.assertEqual(run({"debian/copyright": marker + upstream}).returncode, 0)
        self.assertEqual(run({"debian/copyright": upstream}).returncode, 1)

    def test_no_source_header_passes(self):
        self.assertEqual(run({"a.rs": "fn main() {}\n"}).returncode, 0)

    def test_listed_file_without_its_donor_header_fails(self):
        notice = NOTICE + "acme/lib | MIT | adapted into src/copied.rs\n"
        self.assertEqual(run({"src/copied.rs": "// Source: acme/lib Foo.rs\n"}, notice).returncode, 0)
        gone = run({"src/copied.rs": "fn main() {}\n"}, notice)
        self.assertEqual(gone.returncode, 1)
        self.assertIn("src/copied.rs", gone.stderr)
        self.assertIn("no Source header", gone.stderr)

    def test_header_must_name_a_donor_the_path_is_listed_under(self):
        notice = NOTICE + "other/lib | MIT | copied\nacme/mpl | MPL-2.0 | adapted into src/copied.rs\n"
        wrong = run({"src/copied.rs": "// Source: other/lib Foo.rs\n"}, notice)
        self.assertEqual(wrong.returncode, 1)
        self.assertIn("its Source header names 'other/lib'", wrong.stderr)
        self.assertIn("MPL-2.0 header missing", wrong.stderr)
        marked = run({"src/copied.rs": "// Source: other/lib Foo.rs\n" + MPL}, notice)
        self.assertEqual(marked.returncode, 1)
        self.assertNotIn("MPL-2.0 header missing", marked.stderr)
        self.assertEqual(run({"src/copied.rs": "// Source: acme/mpl Foo.rs\n" + MPL}, notice).returncode, 0)

    def test_shared_provenance_is_allowed(self):
        notice = NOTICE + "acme/lib | MIT | src/shared.rs\nother/lib | MIT | src/shared.rs\n"
        for donor in ("acme/lib", "other/lib"):
            self.assertEqual(run({"src/shared.rs": f"// Source: {donor} Foo.rs\n"}, notice).returncode, 0)
        both = "// Source: acme/mpl X.rs\n// Source: acme/lib Foo.rs\n" + MPL
        self.assertEqual(run({"src/shared.rs": both}, notice).returncode, 0)
        unknown = run({"src/shared.rs": "// Source: acme/lib Foo.rs\n// Source: ghost/repo X.rs\n"}, notice)
        self.assertIn("ghost/repo", unknown.stderr)
        self.assertEqual(unknown.returncode, 1)

    def test_listed_file_that_is_absent_is_not_an_error(self):
        notice = NOTICE + "acme/lib | MIT | adapted into src/removed.rs\n"
        self.assertEqual(run({"a.rs": "fn main() {}\n"}, notice).returncode, 0)

    def test_text_file_that_does_not_decode_is_an_error(self):
        with tempfile.TemporaryDirectory() as root:
            with open(os.path.join(root, "NOTICE"), "w", encoding="utf-8") as f:
                f.write(NOTICE)
            with open(os.path.join(root, "a.swift"), "wb") as f:
                f.write(b"// Source: ghost/repo\n\xff\xfe\n")
            with open(os.path.join(root, "seed"), "wb") as f:
                f.write(b"\xbd\xf3 binary seed\n")
            r = subprocess.run([sys.executable, CHECK, root], capture_output=True, text=True)
        self.assertEqual(r.returncode, 1)
        self.assertIn("a.swift: cannot be read", r.stderr)
        self.assertNotIn("seed", r.stderr)

    def test_unreadable_file_is_an_error(self):
        if os.geteuid() == 0:
            self.skipTest("root reads everything")
        with tempfile.TemporaryDirectory() as root:
            with open(os.path.join(root, "NOTICE"), "w", encoding="utf-8") as f:
                f.write(NOTICE)
            path = os.path.join(root, "locked.swift")
            with open(path, "w", encoding="utf-8") as f:
                f.write("x\n")
            os.chmod(path, 0)
            r = subprocess.run([sys.executable, CHECK, root], capture_output=True, text=True)
        self.assertEqual(r.returncode, 1)
        self.assertIn("locked.swift: cannot be read", r.stderr)


if __name__ == "__main__":
    unittest.main()
