import hashlib
import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class ArchiveManifestTests(unittest.TestCase):
    def test_candidate_matches_all_three_executables(self):
        with tempfile.TemporaryDirectory() as temporary:
            archive = Path(temporary) / "Synthetic Candidate.xcarchive"
            app = archive / "Products/Applications/Trackex.app"
            watch = app / "Watch/TrackexWatch.app"
            widget = watch / "PlugIns/TrackexWatchWidget.appex"
            config = (ROOT / "Config/Version.xcconfig").read_text()
            version = re.search(r"^MARKETING_VERSION = (\S+)", config, re.M)[1]
            commit = "ab" * 20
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
            command = [str(ROOT / "scripts/check-appstore-readiness.sh"), "--archive", str(archive),
                       "--report", str(report), "--candidate", commit, "42"]
            good = subprocess.run(command, capture_output=True, text=True)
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
                    bad = subprocess.run(command, capture_output=True, text=True)
                    self.assertEqual(bad.returncode, 1, bad.stderr)
                    self.assertFalse(report.exists())
                    path.write_bytes(original)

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
