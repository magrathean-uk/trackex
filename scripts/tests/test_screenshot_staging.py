"""tools/appstore/stage_screenshots.py and the two screenshot scripts: a failed run keeps the previous files, and
only the store scenes are framed. Synthetic pictures; every Apple and image tool is a stub."""
import hashlib
import importlib.util
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib
from unittest import mock

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
APPSTORE = os.path.join(ROOT, "tools", "appstore")
spec = importlib.util.spec_from_file_location("stage_screenshots", os.path.join(APPSTORE, "stage_screenshots.py"))
stage = importlib.util.module_from_spec(spec)
spec.loader.exec_module(stage)

UUID = "0123ABCD-0000-1111-2222-333344445555"


def png(size, shade=0, colour_type=2):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    width, height = size
    raw = (b"\x00" + bytes([shade]) * width * (4 if colour_type == 6 else 3)) * height
    return (stage.receipts.PNG_SIGNATURE
            + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, colour_type, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw, 1)) + chunk(b"IEND", b""))


PHONE = png(stage.PHONE_SIZE, 1)
NEW_PHONE = png(stage.PHONE_SIZE, 2)
MEDIUM = png(stage.FRAMED_SIZES["iphone-6.3"], 3)
WATCH = png(stage.WATCH_SIZE, 1)


def write(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data if isinstance(data, bytes) else data.encode())


def tree(folder):
    """Every file and folder under `folder`, with its bytes."""
    found = {}
    for where, folders, files in os.walk(folder):
        for name in folders:
            found[os.path.relpath(os.path.join(where, name), folder) + "/"] = None
        for name in files:
            with open(os.path.join(where, name), "rb") as f:
                found[os.path.relpath(os.path.join(where, name), folder)] = hashlib.sha256(f.read()).hexdigest()
    return found


class Case(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.tmp = os.path.realpath(temp.name)
        self.out = os.path.join(self.tmp, "out")
        for scene in stage.STORE_SCENES:
            write(os.path.join(self.out, "originals", "iphone", scene + ".png"), PHONE)
            for folder in stage.FRAMED_SIZES:
                write(os.path.join(self.out, "framed", folder, scene + ".png"), "old " + scene)
        write(os.path.join(self.out, "originals", "watch", stage.WATCH_SCENE + ".png"), "old watch")
        write(os.path.join(self.out, "complications", "design-complication-inline.png"), "old inline")
        write(os.path.join(self.out, "framed", "manifest.json"), "old manifest")
        write(os.path.join(self.out, "copy.json"), "old copy")
        write(os.path.join(self.out, "sample-routes.txt"), "old routes")
        write(os.path.join(self.out, "receipts.json"), json.dumps(
            {"format": 1, "screenshots": [{"kind": k, "scene": "old " + k} for k in ("iphone", "watch")]}))

    def attachments(self, names, data=NEW_PHONE):
        raw = os.path.join(self.tmp, "raw")
        shutil.rmtree(raw, ignore_errors=True)
        items = []
        for index, name in enumerate(names):
            write(os.path.join(raw, f"{index}.png"), data)
            items.append({"exportedFileName": f"{index}.png",
                          "suggestedHumanReadableName": f"{name}_{index}_{UUID}.png"})
        write(os.path.join(raw, "manifest.json"), json.dumps([{"attachments": items}]))
        return raw

    def watch_shots(self):
        shots = os.path.join(self.tmp, "watch")
        write(os.path.join(shots, "design-watch-tracking.png"), WATCH)
        for family in stage.COMPLICATIONS:
            write(os.path.join(shots, f"design-complication-{family}.png"), png((2, 2)))
        return shots

    def framed(self):
        folder = os.path.join(self.tmp, "framed")
        for name, data in (("iphone-6.9", NEW_PHONE), ("iphone-6.3", MEDIUM)):
            for scene in stage.STORE_SCENES:
                write(os.path.join(folder, name, scene + ".png"), data)
        return folder

    def copy(self, without=()):
        path = os.path.join(self.tmp, "copy.json")
        write(path, json.dumps({"scenes": {s: {"en-GB": {"title": "T", "subtitle": "S"}}
                                           for s in stage.STORE_SCENES if s not in without}}))
        return path

    CAPTURE = ["--build", "1.0 (1)", "--commit", "abc", "--device", "Synthetic", "--runtime", "x-1"]

    def iphone_args(self, raw):
        routes = os.path.join(self.tmp, "routes.txt")
        write(routes, "new routes")
        return ["iphone", raw, self.out, "--routes", routes, *self.CAPTURE]

    def assert_refused(self, argv, words):
        before = tree(self.out)
        with self.assertRaises(SystemExit) as refused:
            stage.main(argv)
        self.assertIn(words, str(refused.exception))
        self.assertEqual(tree(self.out), before)

    def receipts_of(self, kind):
        with open(os.path.join(self.out, "receipts.json")) as f:
            return [e for e in json.load(f)["screenshots"] if e["kind"] == kind]


class StagingTest(Case):
    def test_iphone_replaces_its_own_kind_only(self):
        watch = tree(os.path.join(self.out, "originals", "watch"))
        kept = self.receipts_of("watch")
        stage.main(self.iphone_args(self.attachments([*stage.STORE_SCENES, "appstore-review-map-dark"])))
        entries = self.receipts_of("iphone")
        self.assertEqual(len(entries), 8)
        for entry in entries:
            self.assertEqual(entry["file"], os.path.join(self.out, "originals", "iphone", entry["scene"] + ".png"))
            self.assertTrue(os.path.isfile(entry["file"]))
        self.assertEqual(self.receipts_of("watch"), kept)
        self.assertEqual(tree(os.path.join(self.out, "originals", "watch")), watch)
        self.assertFalse([n for n in os.listdir(self.out) if n.startswith(".stage.")])

    def test_bad_iphone_input_keeps_the_old_files(self):
        scenes = list(stage.STORE_SCENES)
        for raw_names, words in (([], "no appstore-*"),
                                 (scenes[:-1], "missing store scenes: appstore-07-welcome"),
                                 (scenes + scenes[:1], "more than one attachment named appstore-01-map"),
                                 (scenes + ["appstore-review-x"] * 2, "more than one attachment"),
                                 (scenes + ["appstore-08-new"], "unknown scenes")):
            with self.subTest(words=words):
                self.assert_refused(self.iphone_args(self.attachments(raw_names)), words)
        for data, words in ((b"", "not a complete PNG"), (NEW_PHONE[:-20], "not a complete PNG"),
                            (png((4, 4)), "not 1320x2868")):
            with self.subTest(words=words):
                self.assert_refused(self.iphone_args(self.attachments(scenes, data)), words)

    def test_bad_receipts_keep_the_old_files(self):
        write(os.path.join(self.out, "receipts.json"), "{")
        self.assert_refused(self.iphone_args(self.attachments(stage.STORE_SCENES)), "stage_screenshots:")

    def test_watch_replaces_its_own_kind_only(self):
        phone = tree(os.path.join(self.out, "originals", "iphone"))
        kept = self.receipts_of("iphone")
        stage.main(["watch", self.watch_shots(), self.out, *self.CAPTURE])
        self.assertEqual(self.receipts_of("iphone"), kept)
        self.assertEqual(tree(os.path.join(self.out, "originals", "iphone")), phone)
        self.assertEqual([e["scene"] for e in self.receipts_of("watch")], [stage.WATCH_SCENE])
        self.assertEqual(len(os.listdir(os.path.join(self.out, "complications"))), 4)

    def test_a_missing_complication_keeps_the_old_watch_files(self):
        shots = self.watch_shots()
        os.remove(os.path.join(shots, "design-complication-inline.png"))
        self.assert_refused(["watch", shots, self.out, *self.CAPTURE], "design-complication-inline")

    def test_bad_framed_pictures_keep_the_old_files(self):
        for data, words in ((None, "No such file"), (png(stage.PHONE_SIZE, colour_type=6), "alpha"),
                            (png((4, 4)), "not 1320x2868")):
            with self.subTest(words=words):
                folder = self.framed()
                last = os.path.join(folder, "iphone-6.9", "appstore-07-welcome.png")
                if data is None:
                    os.remove(last)
                else:
                    write(last, data)
                self.assert_refused(["frame", folder, self.out, self.copy()], words)

    def test_a_failure_at_any_rename_keeps_the_old_files(self):
        commands = {
            "iphone": lambda: self.iphone_args(self.attachments(stage.STORE_SCENES)),
            "watch": lambda: ["watch", self.watch_shots(), self.out, *self.CAPTURE],
            "frame": lambda: ["frame", self.framed(), self.out, self.copy()],
        }
        rename = os.rename
        for command, argv in commands.items():
            args, before = argv(), tree(self.out)
            for failing in range(1, 20):
                for error in (OSError("injected"), KeyboardInterrupt()):
                    calls = []

                    def flaky(source, target):
                        calls.append(source)
                        if len(calls) == failing:
                            raise error
                        rename(source, target)

                    with self.subTest(command=command, failing=failing, error=type(error).__name__):
                        with mock.patch.object(stage.os, "rename", flaky):
                            try:
                                stage.main(args)
                            except (SystemExit, KeyboardInterrupt):
                                self.assertEqual(tree(self.out), before)
                            else:
                                self.assertLess(len(calls), failing, "a failed rename must fail the run")
                if len(calls) < failing:
                    break
            self.assertGreater(failing, 5, command)
            self.assertNotEqual(tree(self.out), before, command)


class ScriptTest(Case):
    """The shell scripts in a scratch copy of the tree, with stubs first on PATH."""

    def setUp(self):
        super().setUp()
        self.root = os.path.join(self.tmp, "root")
        shutil.copytree(APPSTORE, os.path.join(self.root, "tools", "appstore"),
                        ignore=shutil.ignore_patterns("__pycache__"))
        os.makedirs(os.path.join(self.root, "scripts"))
        shutil.copy(os.path.join(ROOT, "scripts", "package-resolved-guard.sh"), os.path.join(self.root, "scripts"))
        shutil.copy(self.copy(), os.path.join(self.root, "tools", "appstore", "copy.json"))
        self.bin = os.path.join(self.tmp, "bin")
        self.env = dict(os.environ, PATH=self.bin + os.pathsep + os.environ["PATH"],
                        CLEAN_DEV_BUILDS=os.path.join(self.tmp, "builds"), TMPDIR=self.tmp,
                        ASC_SCREENS_BIN=os.path.join(self.bin, "asc-screens"))

    def stub(self, path, body):
        write(path, f"#!{sys.executable}\nimport os, shutil, sys\n{body}\n")
        os.chmod(path, 0o755)

    def script(self, name, *argv, **env):
        return subprocess.run(["bash", os.path.join(self.root, "tools", "appstore", name), *argv],
                              env=dict(self.env, **env), capture_output=True, text=True, timeout=60)

    def frame_stubs(self):
        write(os.path.join(self.tmp, "large.png"), NEW_PHONE)
        write(os.path.join(self.tmp, "medium.png"), MEDIUM)
        self.stub(os.path.join(self.bin, "asc-screens"), f"""
a = sys.argv[1:]
if a[0] != "--check":
    scene = os.listdir(os.path.join(a[0], "iphone"))[0]
    if scene == os.environ.get("FAIL_SCENE"):
        sys.exit(1)
    out = a[a.index("--output-root") + 1]
    os.makedirs(out)
    shutil.copy({os.path.join(self.tmp, "large.png")!r}, os.path.join(out, scene))
""")
        self.stub(os.path.join(self.bin, "magick"),
                  f"shutil.copy({os.path.join(self.tmp, 'medium.png')!r}, sys.argv[-1].split(':', 1)[1])")

    def test_review_pictures_are_not_framed(self):
        self.frame_stubs()
        originals = os.path.join(self.out, "originals", "iphone")
        review = ["appstore-review-" + n for n in
                  ("map-dark", "day-dark", "licences", "onboarding-tracking")]
        for count in (0, 2, 4):
            with self.subTest(review=count):
                for name in review[:count]:
                    write(os.path.join(originals, name + ".png"), PHONE)
                result = self.script("frame-screenshots.sh", self.out)
                self.assertEqual(result.returncode, 0, result.stderr)
                for folder in stage.FRAMED_SIZES:
                    self.assertEqual(sorted(os.listdir(os.path.join(self.out, "framed", folder))),
                                     [s + ".png" for s in stage.STORE_SCENES])
                with open(os.path.join(self.out, "framed", "manifest.json")) as f:
                    self.assertEqual(len(json.load(f)["screenshots"]), 14)

    def test_a_failed_framing_keeps_the_old_files(self):
        self.frame_stubs()
        before = tree(self.out)
        result = self.script("frame-screenshots.sh", self.out, FAIL_SCENE="appstore-07-welcome.png")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(tree(self.out), before)
        shutil.copy(self.copy(without=["appstore-07-welcome"]),
                    os.path.join(self.root, "tools", "appstore", "copy.json"))
        result = self.script("frame-screenshots.sh", self.out)
        self.assertEqual(result.returncode, 1)
        self.assertIn("no en-GB caption for appstore-07-welcome", result.stderr)
        self.assertEqual(tree(self.out), before)

    @unittest.skipUnless(os.path.exists("/usr/libexec/PlistBuddy"), "the export script needs macOS PlistBuddy")
    def test_export_script_publishes_only_a_complete_run(self):
        raw = os.path.join(self.tmp, "raw")
        watch = self.watch_shots()
        self.stub(os.path.join(self.bin, "git"), "print('abc' if 'rev-parse' in sys.argv else '', end='')")
        self.stub(os.path.join(self.bin, "sysctl"), "print('{ 0.0 0.0 0.0 }')")
        self.stub(os.path.join(self.bin, "xcodegen"), "")
        self.stub(os.path.join(self.bin, "xcrun"), f"""
a = sys.argv[1:]
if a[:3] == ["simctl", "list", "runtimes"]:
    print('{{"runtimes": [{{"identifier": "s.watchOS-1", "supportedDeviceTypes": '
          '[{{"identifier": "s.Ultra", "name": "Synthetic Ultra"}}]}}]}}')
elif a[:2] == ["simctl", "create"]:
    print("synthetic-udid")
elif a[0] == "xcresulttool":
    shutil.copytree({raw!r}, a[a.index("--output-path") + 1], dirs_exist_ok=True)
""")
        self.stub(os.path.join(self.bin, "xcodebuild"), """
import plistlib
a = sys.argv[1:]
if "test-without-building" in a:
    assert a[a.index("-collect-test-diagnostics") + 1] == "never"
    print("Test Case 'x testCaptureAppStoreScenes' passed")
else:
    derived = a[a.index("-derivedDataPath") + 1]
    for app in ("iphonesimulator/Trackex.app", "watchsimulator/TrackexWatch.app"):
        where = os.path.join(derived, "Build/Products/Debug-" + app)
        os.makedirs(where, exist_ok=True)
        with open(os.path.join(where, "Info.plist"), "wb") as f:
            plistlib.dump({"CFBundleShortVersionString": "1.0", "CFBundleVersion": "1"}, f)
""")
        self.stub(os.path.join(self.root, "tools", "e2e", "newest_runtime.py"),
                  "sys.stdin.read()\nprint('s.iOS-1' if sys.argv[1] == 'iOS' else 's.watchOS-1')")
        self.stub(os.path.join(self.root, "tools", "e2e", "watch-shots.sh"),
                  f"shutil.copytree({watch!r}, sys.argv[1])")
        env = {"TRACKEX_SHOTS_WARMUP_MIN": "0"}

        self.attachments(stage.STORE_SCENES[:-1])
        before = tree(self.out)
        result = self.script("export-screenshots.sh", self.out, "iphone", **env)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("missing store scenes", result.stderr)
        self.assertEqual(tree(self.out), before)

        self.attachments(stage.STORE_SCENES)
        result = self.script("export-screenshots.sh", self.out, "all", **env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.receipts_of("iphone")), 7)
        self.assertEqual(len(self.receipts_of("watch")), 1)

        os.remove(os.path.join(watch, "design-complication-corner.png"))
        before = tree(self.out)
        result = self.script("export-screenshots.sh", self.out, "watch", **env)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(tree(self.out), before)


if __name__ == "__main__":
    unittest.main()
