"""Tests for scripts/generate-third-party-legal.py. Run: python3 -m unittest discover -s scripts/tests -p 'test_*.py'"""
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("legal", HERE.parent / "generate-third-party-legal.py")
legal = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = legal  # dataclasses look the module up while the file is loaded
SPEC.loader.exec_module(legal)

MIT = "MIT License\n\nCopyright (c) 2020 Someone\n\nPermission is hereby granted, free of charge, to any person\n"


def git(repo, *args):
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True).stdout


def make_checkout(root: Path, name: str, files: dict) -> str:
    repo = root / "checkouts" / name
    repo.mkdir(parents=True)
    git(repo, "init", "-q")
    for file, text in files.items():
        (repo / file).write_text(text)
    git(repo, "add", ".")
    git(repo, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "init")
    return git(repo, "rev-parse", "HEAD").strip()


def write_resolved(root: Path, pins):
    (root / "Package.resolved").write_text(json.dumps({"pins": pins, "version": 3}))


def pin(identity, name, revision, version="1.0.0"):
    return {"identity": identity, "kind": "remoteSourceControl", "location": f"https://github.com/acme/{name}",
            "state": {"revision": revision, "version": version}}


class AppInventoryTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.spm = self.root / "spm"
        # The Xcode-only packages come from the machine's build folder; these cases use only their own pins.
        patcher = mock.patch.object(legal, "xcode_pins", return_value=[])
        patcher.start()
        self.addCleanup(patcher.stop)

    def tearDown(self):
        self.tmp.cleanup()

    def test_reads_licence_at_the_pinned_revision(self):
        rev = make_checkout(self.spm, "GRDB.swift", {"LICENSE": MIT, "README.md": "x"})
        # A later working-tree edit must not leak into the inventory.
        (self.spm / "checkouts" / "GRDB.swift" / "LICENSE").write_text("edited")
        write_resolved(self.root, [pin("grdb.swift", "GRDB.swift", rev, "7.9.0")])
        [component] = legal.app_components(self.root, [self.spm])
        self.assertEqual((component.name, component.version, component.licence), ("GRDB.swift", "7.9.0", "MIT"))
        self.assertEqual([n.label for n in component.notices], ["LICENSE"])
        self.assertEqual(component.notices[0].text, MIT)
        self.assertEqual(component.purl, "pkg:swift/github.com/acme/GRDB.swift@7.9.0")

    def test_missing_checkout_fails_closed(self):
        write_resolved(self.root, [pin("grdb.swift", "GRDB.swift", "a" * 40)])
        with self.assertRaisesRegex(legal.LegalGenerationError, "no SwiftPM checkout"):
            legal.app_components(self.root, [self.spm])

    def test_unknown_package_licence_fails_closed(self):
        rev = make_checkout(self.spm, "Mystery", {"LICENSE": MIT})
        write_resolved(self.root, [pin("mystery", "Mystery", rev)])
        with self.assertRaisesRegex(legal.LegalGenerationError, "no licence recorded"):
            legal.app_components(self.root, [self.spm])

    def test_text_that_does_not_match_the_recorded_licence_fails(self):
        rev = make_checkout(self.spm, "GRDB.swift", {"LICENSE": "All rights reserved.\n"})
        write_resolved(self.root, [pin("grdb.swift", "GRDB.swift", rev)])
        with self.assertRaisesRegex(legal.LegalGenerationError, "do not read as MIT"):
            legal.app_components(self.root, [self.spm])


def node(pid, *deps):
    return {"id": pid, "deps": [{"pkg": d, "dep_kinds": [{"kind": k, "target": None}]} for d, k in deps]}


class HubInventoryTests(unittest.TestCase):
    def test_closure_keeps_normal_edges_only(self):
        metadata = {"resolve": {"root": "root", "nodes": [
            node("root", ("a", None), ("devonly", "dev"), ("buildonly", "build")),
            node("a", ("b", None)), node("b"), node("devonly", ("c", None)), node("buildonly"), node("c"),
        ]}}
        self.assertEqual(legal.normal_closure(metadata), {"a", "b"})

    def test_the_walk_stops_at_a_proc_macro_edge(self):
        """A library only a proc macro needs (syn, here) is not in the binary; one the binary also needs stays."""
        metadata = {
            "packages": [{"id": "derive", "targets": [{"kind": ["proc-macro"]}]}, {"id": "a", "targets": [{"kind": ["lib"]}]}],
            "resolve": {"root": "root", "nodes": [
                node("root", ("derive", None), ("a", None)),
                node("derive", ("syn", None), ("shared", None)), node("syn", ("quote", None)), node("quote"),
                node("a", ("shared", None)), node("shared"),
            ]},
        }
        self.assertEqual(legal.normal_closure(metadata), {"derive", "a", "shared"})

    def test_proc_macro_crates_are_recognised(self):
        self.assertTrue(legal.is_proc_macro({"targets": [{"kind": ["proc-macro"]}]}))
        self.assertFalse(legal.is_proc_macro({"targets": [{"kind": ["lib"]}, {"kind": ["custom-build"]}]}))

    def crate(self, root: Path, name, files, licence="MIT"):
        src = root / f"{name}-1.0.0"
        src.mkdir(parents=True)
        (src / "Cargo.toml").write_text("[package]\n")
        for file, text in files.items():
            (src / file).write_text(text)
        return {"name": name, "version": "1.0.0", "license": licence, "manifest_path": str(src / "Cargo.toml")}

    def test_crate_notices_read_every_licence_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            package = self.crate(Path(tmp), "dual", {"LICENSE-MIT": MIT, "LICENSE-APACHE": "Apache License\n", "lib.rs": ""})
            notices = legal.crate_notices(package, Path(tmp))
            self.assertEqual([n.label for n in notices], ["LICENSE-APACHE", "LICENSE-MIT"])

    def test_crate_without_licence_file_fails_unless_listed(self):
        with tempfile.TemporaryDirectory() as tmp:
            package = self.crate(Path(tmp), "bare", {"README.md": "hi"})
            with self.assertRaisesRegex(legal.LegalGenerationError, "no LICENSE/COPYING/NOTICE"):
                legal.crate_notices(package, Path(tmp))

    def test_listed_fallback_uses_the_repository_text_and_checks_the_declared_licence(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "LICENSES").mkdir()
            (root / "LICENSES" / "Apache-2.0.txt").write_text("Apache License\nVersion 2.0\n")
            fallbacks = {("bare", "1.0.0"): ("MIT OR Apache-2.0", "Apache-2.0", Path("LICENSES/Apache-2.0.txt"))}
            with mock.patch.dict(legal.CRATE_FALLBACKS, fallbacks, clear=True):
                package = self.crate(root / "src", "bare", {}, licence="MIT OR Apache-2.0")
                [notice] = legal.crate_notices(package, root)
                self.assertIn("elected from MIT OR Apache-2.0", notice.label)
                self.assertEqual(notice.text, "Apache License\nVersion 2.0\n")
                package["license"] = "MIT"
                with self.assertRaisesRegex(legal.LegalGenerationError, "update CRATE_FALLBACKS"):
                    legal.crate_notices(package, root)


class RenderAndCheckTests(unittest.TestCase):
    def component(self, name, text):
        notice = legal.make_notice("LICENSE", text.encode(), name)
        return legal.Component(name, "1.0.0", "MIT", None, f"pkg:cargo/{name}@1.0.0", "crates.io", (notice,))

    def test_identical_texts_appear_once_and_a_backtick_run_cannot_close_the_fence(self):
        text = MIT + "````\n"
        out = legal.render_notices("T", ["intro"], [self.component("a", text), self.component("b", text)]).decode()
        self.assertEqual(out.count("### Text "), 1)
        self.assertIn("Used by: a 1.0.0, b 1.0.0.", out)
        self.assertIn("`````text\n", out)

    def test_sbom_is_cyclonedx_and_carries_the_text_only_when_asked(self):
        comps = [self.component("a", MIT)]
        with_text = json.loads(legal.render_sbom("P", "s", "lock", "0" * 64, comps, include_text=True))
        without = json.loads(legal.render_sbom("P", "s", "lock", "0" * 64, comps, include_text=False))
        self.assertEqual((with_text["bomFormat"], with_text["specVersion"]), ("CycloneDX", "1.5"))
        self.assertEqual(with_text["components"][0]["licenses"][0]["license"]["text"]["content"], MIT.rstrip("\n"))
        self.assertNotIn("text", without["components"][0]["licenses"][0]["license"])

    def test_compound_licences_are_expressions_and_relationships_are_listed(self):
        for declared, want in (("MIT OR Apache-2.0", "MIT OR Apache-2.0"), ("MIT/Apache-2.0", "MIT OR Apache-2.0"),
                               ("Apache-2.0 / MIT", "Apache-2.0 OR MIT"), ("ISC AND (Apache-2.0 OR ISC)", "ISC AND (Apache-2.0 OR ISC)")):
            self.assertEqual(legal.spdx_expression(declared), want)
        self.assertIsNone(legal.spdx_expression("MIT"))
        a, b = self.component("a", MIT), self.component("b", MIT)
        a = legal.Component(**{**a.__dict__, "licence": "MIT/Apache-2.0", "depends_on": (b.purl,),
                               "properties": (("trackex:bundled-sqlite-version", "3.0.0"),)})
        b = legal.Component(**{**b.__dict__, "depends_on": ()})
        hub = json.loads(legal.render_sbom("P", "s", "lock", "0" * 64, [a, b], include_text=False))
        self.assertEqual(hub["components"][0]["licenses"], [{"expression": "MIT OR Apache-2.0"}])
        self.assertEqual(hub["components"][1]["licenses"], [{"license": {"name": "MIT"}}])
        self.assertIn({"name": "trackex:bundled-sqlite-version", "value": "3.0.0"}, hub["components"][0]["properties"])
        self.assertEqual(hub["dependencies"], [{"ref": a.purl, "dependsOn": [b.purl]}, {"ref": b.purl, "dependsOn": []}])
        # The inventory that carries licence texts keeps the name, and records no relationships.
        app = json.loads(legal.render_sbom("P", "s", "lock", "0" * 64, [self.component("c", MIT)], include_text=True))
        self.assertNotIn("dependencies", app)

    def test_bundled_sqlite_version_is_read_from_the_header(self):
        with tempfile.TemporaryDirectory() as tmp:
            crate = Path(tmp) / "libsqlite3-sys-1.0.0"
            (crate / "sqlite3").mkdir(parents=True)
            (crate / "Cargo.toml").write_text("[package]\n")
            package = {"name": "libsqlite3-sys", "manifest_path": str(crate / "Cargo.toml")}
            with self.assertRaises(legal.LegalGenerationError):
                legal.bundled_sqlite_version(package)
            (crate / "sqlite3" / "sqlite3.h").write_text('#define SQLITE_VERSION        "3.54.1"\n#define SQLITE_VERSION_NUMBER 3054001\n')
            self.assertEqual(legal.bundled_sqlite_version(package), "3.54.1")

    def test_check_reports_stale_and_missing_files_and_write_fixes_them(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            docs = {Path("a.json"): b"fresh\n", Path("sub/b.md"): b"fresh\n"}
            (root / "a.json").write_text("old\n")
            with mock.patch.object(legal, "generated_documents", return_value=docs):
                with mock.patch("sys.stderr"):
                    self.assertEqual(legal.main(["--check", "--root", tmp]), 1)
                with mock.patch("sys.stdout"):
                    self.assertEqual(legal.main(["--write", "--root", tmp]), 0)
                    self.assertEqual(legal.main(["--check", "--root", tmp]), 0)
            self.assertEqual((root / "sub/b.md").read_bytes(), b"fresh\n")

    def test_generation_error_fails_the_run(self):
        error = legal.LegalGenerationError("boom")
        with mock.patch.object(legal, "generated_documents", side_effect=error), mock.patch("sys.stderr"):
            self.assertEqual(legal.main(["--check"]), 1)


if __name__ == "__main__":
    unittest.main()
