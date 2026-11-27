import plistlib
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class ArchiveManifestTests(unittest.TestCase):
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
