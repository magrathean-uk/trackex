"""Tests for tools/e2e/newest_runtime.py and its callers, with made-up runtime lists. Starts no simulator."""
import json
import os
import pathlib
import random
import re
import subprocess
import sys
import tempfile
import unittest

TOOLS = pathlib.Path(__file__).resolve().parents[2]
SELECTOR = TOOLS / "e2e" / "newest_runtime.py"
PREFIX = "com.apple.CoreSimulator.SimRuntime."


def runtime(name, devices=(), **extra):
    kinds = [{"identifier": "com.apple.CoreSimulator.SimDeviceType." + device} for device in devices]
    return {"identifier": PREFIX + name, "supportedDeviceTypes": kinds, **extra}


def select(runtimes, *arguments):
    done = subprocess.run(
        [sys.executable, "-I", "-B", str(SELECTOR), *arguments], input=json.dumps({"runtimes": runtimes}),
        capture_output=True, text=True, check=True)
    return done.stdout.removesuffix("\n").replace(PREFIX, "").replace("com.apple.CoreSimulator.SimDeviceType.", "")


class NewestRuntimeTests(unittest.TestCase):
    def assert_newest(self, expected, names, platform="iOS"):
        """In every order that is tried."""
        order = random.Random(1)
        for _ in range(8):
            order.shuffle(names)
            self.assertEqual(select([runtime(name) for name in names], platform), expected, names)

    def test_versions_compare_as_numbers(self):
        self.assert_newest("iOS-26-10", ["iOS-26-9", "iOS-26-10", "iOS-26-2"])
        self.assert_newest("iOS-100-0", ["iOS-99-9", "iOS-100-0", "iOS-9-9"])
        self.assert_newest("watchOS-26-10", ["watchOS-26-9", "watchOS-26-10", "iOS-27-0"], "watchOS")

    def test_a_patch_is_newer_than_its_release(self):
        self.assert_newest("iOS-26-9-10", ["iOS-26-9", "iOS-26-9-9", "iOS-26-9-10", "iOS-26-8-11"])

    def test_other_platforms_and_the_one_device_runtime_stay_out(self):
        self.assert_newest("iOS-26-9", ["iOS-26-9", "iOS-26-10-iPhone19", "watchOS-27-0", "tvOS-28-0", "xrOS-28-0"])

    def test_variants_of_one_version(self):
        self.assert_newest("iOS-26-10", ["iOS-26-10", "iOS-26-10-Internal", "iOS-26-9"])
        builds = [runtime("watchOS-26-10", ["Apple-Watch-SE"], buildversion="23R1"),
                  runtime("watchOS-26-10", ["Apple-Watch-Ultra-3-49mm"], buildversion="23R2")]
        for listed in (builds, builds[::-1]):
            self.assertEqual(select(listed, "watchOS", "--device-type"), "watchOS-26-10 Apple-Watch-Ultra-3-49mm")

    def test_the_later_build_wins_over_the_name(self):
        builds = [runtime("watchOS-26-10-B", buildversion="23R9"), runtime("watchOS-26-10-A", buildversion="23R10")]
        for listed in (builds, builds[::-1]):
            self.assertEqual(select(listed, "watchOS"), "watchOS-26-10-A")

    def test_the_build_wins_before_the_identifier_breaks_a_tie(self):
        """Each pair lists the newer build under the identifier that the name alone would put last."""
        for older, newer in (
                (("iOS-26-10", "23R9"), ("iOS-26-10-Internal", "23R10")),
                (("iOS-26-10-B", "23R9"), ("iOS-26-10-A", "23R9a")),
                (("iOS-26-10-Z", "23A900"), ("iOS-26-10-Internal-A", "23B1"))):
            builds = [runtime(name, buildversion=build) for name, build in (older, newer)]
            for listed in (builds, builds[::-1]):
                self.assertEqual(select(listed, "iOS"), newer[0], (older, newer))

    def test_the_version_field_carries_the_patch(self):
        builds = [runtime("iOS-26-4", ["iPhone-A"], version="26.4", buildversion="23Z900"),
                  runtime("iOS-26-4", ["iPhone-B"], version="26.4.1", buildversion="23E1")]
        for listed in (builds, builds[::-1]):
            self.assertEqual(select(listed, "iOS", "--device-type"), "iOS-26-4 iPhone-B")

    def test_nothing_fits(self):
        self.assertEqual(select([], "iOS"), "")
        self.assertEqual(select([runtime("iOS-26-9")], "watchOS", "--device-type"), "")

    def test_the_device_type_comes_from_the_newest_runtime(self):
        listed = [runtime("watchOS-26-9", ["Apple-Watch-Ultra-2-49mm"]),
                  runtime("watchOS-26-10", ["Apple-Watch-Series-11-42mm", "Apple-Watch-SE"])]
        self.assertEqual(select(listed, "watchOS", "--device-type"), "watchOS-26-10 Apple-Watch-SE")
        listed[1]["supportedDeviceTypes"][:0] = listed[0]["supportedDeviceTypes"]
        self.assertEqual(select(listed, "watchOS", "--device-type"), "watchOS-26-10 Apple-Watch-Ultra-2-49mm")

    def test_a_wrong_call_is_refused(self):
        for arguments in ([], ["tvOS"], ["iOS", "--other"]):
            done = subprocess.run([sys.executable, "-I", "-B", str(SELECTOR), *arguments], input="{}", capture_output=True,
                                  text=True, check=False)
            self.assertEqual(done.returncode, 2)

    def test_the_screenshot_script_asks_for_both_platforms(self):
        """`newest_runtime` as export-screenshots.sh calls it, against a stand-in for xcrun."""
        script = (TOOLS / "appstore" / "export-screenshots.sh").read_text()
        function = re.search(r"^newest_runtime\(\) \{.*?\}$", script, re.MULTILINE | re.DOTALL).group()
        calls = re.findall(r'"\$\((newest_runtime \S+)\)"', script)
        self.assertEqual(len(calls), 2)
        listed = json.dumps({"runtimes": [runtime(name) for name in ("iOS-26-10", "iOS-26-9", "watchOS-26-10", "watchOS-26-9")]})
        with tempfile.TemporaryDirectory() as folder:
            stand_in = pathlib.Path(folder) / "xcrun"
            stand_in.write_text("#!/bin/sh\ncat <<'EOF'\n" + listed + "\nEOF\n")
            stand_in.chmod(0o755)
            for call, expected in zip(calls, ("iOS-26-10", "watchOS-26-10")):
                done = subprocess.run(
                    ["bash", "-c", function + "\n" + call], capture_output=True, text=True, check=True,
                    env={"PATH": folder + os.pathsep + os.environ["PATH"], "ROOT": str(TOOLS.parent)})
                self.assertEqual(done.stdout.strip(), PREFIX + expected)


if __name__ == "__main__":
    unittest.main()
