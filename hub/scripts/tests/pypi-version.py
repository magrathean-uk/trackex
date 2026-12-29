"""Tests hub/scripts/pypi-version.py with synthetic PyPI metadata (no network)."""
import importlib.util
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "pypi_version", Path(__file__).resolve().parent.parent / "pypi-version.py"
)
pypi_version = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pypi_version)


def entry(filename):
    kind = "sdist" if filename.endswith(".tar.gz") else "bdist_wheel"
    return {"filename": filename, "packagetype": kind}


def wheel(tags, value="1.2.4"):
    return entry(f"trackex_hub-{value}-py3-none-{tags}.whl")


MAC = wheel("macosx_13_0_arm64.macosx_13_0_universal2.macosx_13_0_x86_64")
X86 = wheel("manylinux_2_17_x86_64.manylinux2014_x86_64.musllinux_1_1_x86_64")
ARM = wheel("manylinux_2_17_aarch64.manylinux2014_aarch64.musllinux_1_1_aarch64")
SOURCE = entry("trackex_hub-1.2.4.tar.gz")
COMPLETE = [MAC, X86, ARM, SOURCE]


def check(files, old=(1, 2, 3), new=(1, 2, 4), latest="1.2.4"):
    releases = {} if files is None else {"1.2.4": files}
    return pypi_version.release(old, new, {"info": {"version": latest}, "releases": releases})


class Release(unittest.TestCase):
    def refused(self, files, *texts):
        with self.assertRaises(ValueError) as raised:
            check(files)
        for text in ("Incomplete PyPI release", "original artefacts", *texts):
            self.assertIn(text, str(raised.exception))

    def test_complete_release_is_published_in_any_order(self):
        self.assertEqual(check(COMPLETE), "")
        self.assertEqual(check(COMPLETE[::-1]), "")

    def test_each_missing_file_is_named(self):
        slots = ("macOS universal2", "Linux x86_64", "Linux aarch64", "sdist")
        for index, slot in enumerate(slots):
            with self.subTest(slot):
                self.refused(COMPLETE[:index] + COMPLETE[index + 1 :], f"missing: {slot};")
        self.refused([], "missing: Linux aarch64")

    def test_duplicate_mac_wheel_cannot_stand_in_for_linux(self):
        second = wheel("macosx_14_0_arm64.macosx_14_0_universal2.macosx_14_0_x86_64")
        self.refused([MAC, second, X86, SOURCE], "missing: Linux aarch64", "duplicated: macOS universal2")
        self.refused([MAC, MAC, X86, SOURCE], "missing: Linux aarch64")

    def test_extra_and_unexpected_files(self):
        self.refused(COMPLETE + [MAC], "duplicated: macOS universal2")
        for other in (
            wheel("win_amd64"),
            wheel("macosx_13_0_x86_64"),
            wheel("musllinux_1_1_aarch64"),
            wheel("manylinux2014_aarch64", "1.2.3"),
            entry("trackex_hub-1.2.3.tar.gz"),
        ):
            with self.subTest(other["filename"]):
                self.refused(COMPLETE + [other], f"unexpected {other['filename']}")
                self.refused([MAC, X86, other, SOURCE], "missing: Linux aarch64")

    def test_wrong_package_type(self):
        self.refused([MAC, X86, dict(ARM, packagetype="sdist"), SOURCE], "missing: Linux aarch64")

    def test_new_version_and_downgrades(self):
        self.assertEqual(check(None, latest="1.2.3"), "1.2.4")
        self.assertEqual(check(None, old=(1, 2, 4)), "")
        with self.assertRaisesRegex(ValueError, "downgrade"):
            check(COMPLETE, old=(1, 2, 5))
        with self.assertRaisesRegex(ValueError, "must exceed"):
            check(None, latest="1.3.0")


if __name__ == "__main__":
    unittest.main()
