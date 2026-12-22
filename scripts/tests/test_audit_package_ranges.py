import importlib.util
import pathlib
import unittest

spec = importlib.util.spec_from_file_location(
    "audit_package_ranges", pathlib.Path(__file__).resolve().parents[1] / "audit-package-ranges.py")
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)


class PackageRanges(unittest.TestCase):
    def test_exact_passes(self):
        self.assertEqual(audit.offending('.package(url: "https://example.test/a", exact: "1.2.3"),'), [])

    def test_single_line_range_fails(self):
        self.assertEqual(len(audit.offending('.package(url: "https://example.test/a", from: "1.0.0"),')), 1)

    def test_range_split_over_lines_fails(self):
        source = '''let x = [
    .package(
        url: "https://example.test/a",
        "1.0.0"
            ..<
            "2.0.0"
    ),
]'''
        found = audit.offending(source)
        self.assertEqual([line for line, _ in found], [2])

    def test_keyword_on_its_own_line_fails(self):
        for word in ("branch", "revision", "from"):
            source = f'.package(\n  url: "u",\n  {word}: "x"\n)'
            self.assertEqual(len(audit.offending(source)), 1, word)

    def test_comments_and_strings_do_not_count(self):
        source = '.package(url: "https://example.test/from: x...", exact: "1.0.0") // from: "1.0.0"\n/* branch: main */'
        self.assertEqual(audit.offending(source), [])

    def test_only_the_offending_call_is_reported(self):
        source = '.package(url: "a", exact: "1.0.0"),\n.package(url: "b",\n  upToNextMinor(from: "1.0.0")),'
        self.assertEqual([line for line, _ in audit.offending(source)], [2])


if __name__ == "__main__":
    unittest.main()
