import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CHECK = str(ROOT / "scripts/check-appstore-readiness.sh")
VERSION = re.search(r"^MARKETING_VERSION\s*=\s*(\S+)", (ROOT / "Config/Version.xcconfig").read_text(), re.M)[1]


def tree_with_listing(folder, version, text="Bug fixes."):
    """This checkout, linked, with a metadata.md whose What's New is for `version`."""
    root = Path(folder) / "tree"
    root.mkdir()
    for entry in ROOT.iterdir():
        if entry.name not in ("docs", ".git"):
            (root / entry.name).symlink_to(entry)
    for part in ("appstore", "legal"):
        (root / "docs" / part).mkdir(parents=True)
        for entry in (ROOT / "docs" / part).glob("*.md"):
            shutil.copyfile(entry, root / "docs" / part / entry.name)
    metadata = root / "docs/appstore/metadata.md"
    section = f"## What's New\n\nVersion: {version}\n\n```text\n{text}\n```\n\n"
    changed, count = re.subn(r"(?ms)^## What's New\n.*?(?=^## )", section, metadata.read_text())
    assert count == 1, "metadata.md has one What's New section"
    metadata.write_text(changed)
    return dict(os.environ, TRACKEX_ROOT=str(root))


class ListingTests(unittest.TestCase):
    def run_check(self, environment, *arguments):
        result = subprocess.run([CHECK, *arguments], capture_output=True, text=True, env=environment)
        return result.returncode, result.stdout + result.stderr

    def test_only_a_text_for_this_version_closes_the_gap(self):
        for version, text, code in ((VERSION, "Bug fixes.", 0), ("1.0.0", "Bug fixes.", 77), (VERSION, "", 77)):
            with self.subTest(version=version, text=text), tempfile.TemporaryDirectory() as temporary:
                environment = tree_with_listing(temporary, version, text)
                got, out = self.run_check(environment, "--listing")
                self.assertEqual((got, "GAP:" in out), (code, code == 77), out)
                # The tree itself is sound either way: the plain check passes and still names the gap.
                got, out = self.run_check(environment)
                self.assertEqual((got, "GAP:" in out), (0, code == 77), out)

    def test_a_text_over_the_limit_fails(self):
        with tempfile.TemporaryDirectory() as temporary:
            got, out = self.run_check(tree_with_listing(temporary, VERSION, "x" * 4001))
            self.assertEqual((got, "What's New is 4001 characters" in out), (1, True), out)


    def test_listing_needs_a_valid_version_and_reads_no_target(self):
        for config, code in ((f"MARKETING_VERSION = {VERSION}\n", 0), ("MARKETING_VERSION = \n", 1),
                             ("CURRENT_PROJECT_VERSION = 1\n", 1), ("MARKETING_VERSION = 2027.1\n", 1),
                             ("MARKETING_VERSION = 0.9.0\n", 1), (None, 1)):
            with self.subTest(config=config), tempfile.TemporaryDirectory() as temporary:
                environment = tree_with_listing(temporary, VERSION)
                root = Path(environment["TRACKEX_ROOT"])
                # Links only are removed: nothing of the checkout itself is written or deleted.
                for name in ("App", "Sources", "project.yml", "Config"):
                    (root / name).unlink()
                (root / "Config").mkdir()
                if config is not None:
                    (root / "Config/Version.xcconfig").write_text(config)
                got, out = self.run_check(environment, "--listing")
                self.assertEqual(got, code, out)
                self.assertNotIn("Traceback", out)
                if code:
                    self.assertIn("FAIL: Config/Version.xcconfig: MARKETING_VERSION", out)


class PictureTests(unittest.TestCase):
    """The pictures in a disposable repository that tracks a copy of App, links kept as links."""
    LINK = "App/iOS/Watch/WatchPhoneStatus.swift"
    TARGET = "App/Watch/UI/WatchPhoneStatus.swift"

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.environment = tree_with_listing(temporary.name, VERSION)
        self.root = Path(self.environment["TRACKEX_ROOT"])
        (self.root / "App").unlink()
        shutil.copytree(ROOT / "App", self.root / "App", symlinks=True)
        self.git("init", "-q")

    def git(self, *arguments):
        identity = ("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false")
        return subprocess.run(["git", *identity, *arguments], cwd=self.root, check=True, capture_output=True,
                              text=True).stdout.strip()

    def commit(self, message):
        self.git("add", "App")
        self.git("commit", "-qm", message)
        return self.git("rev-parse", "HEAD")

    def change(self, path):
        screen = self.root / path
        screen.write_text(screen.read_text() + "// changed\n")

    def pictures_gap(self, taken_from, kind="iphone"):
        folder = self.root / "docs/appstore/screenshots"
        folder.mkdir(exist_ok=True)
        shot = {"kind": kind, "scene": "appstore-06-settings", "commit": taken_from}
        (folder / "receipts.json").write_text(json.dumps({"format": 1, "screenshots": [shot]}))
        result = subprocess.run([CHECK], capture_output=True, text=True, env=self.environment)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stderr

    def test_a_screen_changed_after_the_capture_is_named(self):
        before = self.commit("before")
        self.assertNotIn("GAP:", self.pictures_gap(before))
        self.change("App/iOS/Shell/SettingsRoot.swift")
        after = self.commit("after")
        self.assertIn("App/iOS/Shell/SettingsRoot.swift", self.pictures_gap(before))
        self.assertIn("App/iOS/Shell/SettingsRoot.swift", self.pictures_gap(before + "+changes"))
        self.assertNotIn("GAP:", self.pictures_gap(after))
        self.assertIn("does not hold", self.pictures_gap("0123456789"))

    def test_a_change_behind_a_link_is_named(self):
        before = self.commit("before")
        self.change(self.TARGET)
        after = self.commit("the file behind the link")
        gap = self.pictures_gap(before)
        self.assertIn(f"1 file(s) of the screens changed since: {self.TARGET}\n", gap)
        self.assertNotIn("GAP:", self.pictures_gap(after))
        self.assertIn("does not hold", self.pictures_gap("0123456789"))
        # The Watch pictures follow their own folder, and no other Watch file reaches the iPhone's.
        self.assertIn(self.TARGET, self.pictures_gap(before, "watch"))
        self.change("App/Watch/UI/WatchStatus.swift")
        self.commit("a Watch file no iPhone link leads to")
        self.assertNotIn("GAP:", self.pictures_gap(after))
        self.assertIn("App/Watch/UI/WatchStatus.swift", self.pictures_gap(after, "watch"))

    def test_a_link_led_elsewhere_is_named_and_followed(self):
        before = self.commit("before")
        link = self.root / self.LINK
        link.unlink()
        link.symlink_to("../../Watch/UI/WatchStatus.swift")
        moved = self.commit("the link leads to another file")
        self.assertIn(self.LINK, self.pictures_gap(before))
        self.assertNotIn("GAP:", self.pictures_gap(moved))
        self.change(self.TARGET)
        self.commit("the file it no longer leads to")
        self.assertNotIn("GAP:", self.pictures_gap(moved))
        self.change("App/Watch/UI/WatchStatus.swift")
        self.commit("the file it leads to now")
        self.assertIn("App/Watch/UI/WatchStatus.swift", self.pictures_gap(moved))

    def test_a_link_git_cannot_read_is_named(self):
        before = self.commit("before")
        blob = self.git("rev-parse", f"HEAD:{self.LINK}")
        (self.root / ".git/objects" / blob[:2] / blob[2:]).unlink()
        self.assertIn(f"the link {self.LINK} cannot be read here", self.pictures_gap(before))

    def test_a_folder_of_links_or_targets_git_cannot_read_is_named(self):
        before = self.commit("before")
        tree = self.git("rev-parse", "HEAD:App/Watch/UI")
        (self.root / ".git/objects" / tree[:2] / tree[2:]).unlink()
        gap = self.pictures_gap(before)
        self.assertIn(f"the target of the link {self.LINK} cannot be read here", gap)
        self.assertIn("the links in App/Watch cannot be read here", gap)

    def test_a_link_out_of_the_repository_is_left_alone(self):
        elsewhere = self.root.parent / "elsewhere.swift"
        untracked = self.root / "elsewhere.swift"
        for path in (elsewhere, untracked):
            path.write_text("// before\n")
        (self.root / "App/iOS/Outside.swift").symlink_to("../../../elsewhere.swift")
        (self.root / "App/iOS/Absolute.swift").symlink_to(elsewhere)
        (self.root / "App/iOS/Untracked.swift").symlink_to("../../elsewhere.swift")
        before = self.commit("links this repository does not follow")
        for path in (elsewhere, untracked):
            path.write_text("// after\n")
        self.assertNotIn("GAP:", self.pictures_gap(before))


class ArchiveManifestTests(unittest.TestCase):
    def test_candidate_matches_all_three_executables(self):
        with tempfile.TemporaryDirectory() as temporary:
            archive = Path(temporary) / "Synthetic Candidate.xcarchive"
            app = archive / "Products/Applications/Trackex.app"
            watch = app / "Watch/TrackexWatch.app"
            widget = watch / "PlugIns/TrackexWatchWidget.appex"
            version = VERSION
            commit = "ab" * 20
            environment = tree_with_listing(temporary, version)
            for bundle, source, suffix in ((app, "iOS", ""), (watch, "Watch", ".watchkitapp"),
                                           (widget, "WatchWidget", ".watchkitapp.widget")):
                bundle.mkdir(parents=True)
                shutil.copyfile(ROOT / "App" / source / "PrivacyInfo.xcprivacy", bundle / "PrivacyInfo.xcprivacy")
                info = {"CFBundleIdentifier": "com.magrathean.trackex" + suffix, "TrackexCommit": commit,
                        "CFBundleShortVersionString": version, "CFBundleVersion": "42",
                        "CFBundleExecutable": source, "ITSAppUsesNonExemptEncryption": False}
                (bundle / "Info.plist").write_bytes(plistlib.dumps(info))
                (bundle / source).write_bytes(source.encode())
                (bundle / source).chmod(0o755)
            report = Path(temporary) / "report.md"
            command = [CHECK, "--archive", str(archive), "--report", str(report), "--candidate", commit, "42"]
            good = subprocess.run(command, capture_output=True, text=True, env=environment)
            self.assertEqual(good.returncode, 0, good.stderr)
            for source in ("iOS", "Watch", "WatchWidget"):
                self.assertIn(hashlib.sha256(source.encode()).hexdigest(), report.read_text())
            report.unlink()
            for bundle, key, wrong in ((app, "TrackexCommit", "unknown"), (watch, "CFBundleVersion", "41"),
                                       (widget, "CFBundleShortVersionString", "0.0.0"),
                                       (widget, "CFBundleIdentifier", "wrong"), (widget, "CFBundleExecutable", "missing")):
                with self.subTest(key=key):
                    path = bundle / "Info.plist"
                    original = path.read_bytes()
                    path.write_bytes(plistlib.dumps({**plistlib.loads(original), key: wrong}))
                    bad = subprocess.run(command, capture_output=True, text=True, env=environment)
                    self.assertEqual(bad.returncode, 1, bad.stderr)
                    self.assertFalse(report.exists())
                    path.write_bytes(original)
            stale = tree_with_listing(tempfile.mkdtemp(dir=temporary), "1.0.0")
            refused = subprocess.run(command, capture_output=True, text=True, env=stale)
            self.assertEqual((refused.returncode, report.exists()), (1, False), refused.stderr)
            self.assertIn("What's New is for 1.0.0", refused.stderr)

    def test_a_packaged_manifest_must_keep_source_reasons(self):
        with tempfile.TemporaryDirectory() as temporary:
            archive = Path(temporary)
            app = archive / "Products/Applications/Trackex.app"
            watch = app / "Watch/TrackexWatch.app"
            widget = watch / "PlugIns/TrackexWatchWidget.appex"
            for bundle, source in ((app, "iOS"), (watch, "Watch"), (widget, "WatchWidget")):
                bundle.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT / "App" / source / "PrivacyInfo.xcprivacy", bundle / "PrivacyInfo.xcprivacy")
            config = (ROOT / "Config/Version.xcconfig").read_text()
            version = re.search(r"^MARKETING_VERSION\s*=\s*(\S+)", config, re.M)[1]
            info = {"CFBundleShortVersionString": version, "ITSAppUsesNonExemptEncryption": False}
            (app / "Info.plist").write_bytes(plistlib.dumps(info))

            command = [str(ROOT / "scripts/check-appstore-readiness.sh"), "--archive", str(archive)]
            original = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(original.returncode, 0, original.stderr)

            manifest = watch / "PrivacyInfo.xcprivacy"
            stripped = plistlib.loads(manifest.read_bytes())
            del stripped["NSPrivacyAccessedAPITypes"]
            manifest.write_bytes(plistlib.dumps(stripped))
            rejected = subprocess.run(command, capture_output=True, text=True)
            self.assertEqual(rejected.returncode, 1)
            self.assertIn("required-reason API declarations differ", rejected.stderr)


if __name__ == "__main__":
    unittest.main()
