"""Tests for the contract checker and the schema validator, and that the history fixtures match their scenario."""
import json
from datetime import datetime
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import check  # noqa: E402
import make_history  # noqa: E402
import reference as ref  # noqa: E402
from schemalite import SchemaError, Validator, check_format, strict_load  # noqa: E402

ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
FIX = os.path.join(ROOT, "fixtures")


def load(*parts):
    return strict_load(os.path.join(FIX, *parts))


class CopiedRepo(unittest.TestCase):
    """Each test gets a scratch copy of docs/api/schemas and fixtures to break."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="contract-test-")
        shutil.copytree(os.path.join(ROOT, "docs", "api", "schemas"), os.path.join(self.tmp, "docs", "api", "schemas"))
        shutil.copytree(FIX, os.path.join(self.tmp, "fixtures"))

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def path(self, *parts):
        return os.path.join(self.tmp, *parts)

    def problems(self):
        return check.check(self.tmp)[0]


class CheckerTests(CopiedRepo):
    def test_invalid_fixture_in_valid_folder_fails(self):
        src = self.path("fixtures", "overland", "invalid", "overland-batch--latitude-out-of-range.json")
        dst = self.path("fixtures", "overland", "valid", "overland-batch--latitude-out-of-range.json")
        shutil.move(src, dst)
        problems = self.problems()
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("valid/overland-batch--latitude-out-of-range.json: invalid against overland-batch", problems[0])

    def test_a_schema_that_cannot_be_loaded_is_a_diagnostic(self):
        schema = self.path("docs", "api", "schemas", "health.schema.json")
        for text, reason in (
            ('{"properties": {}, "properties": {"x": {"patternProperties": {}}}}', "duplicate key 'properties'"),
            ('{"properties": {"x": {"patternProperties": {}}}, "properties": {}}', "duplicate key 'properties'"),
            ('{"type": ', "cannot load health.schema.json"),
            ('{"$ref": "absent.schema.json#/$defs/x"}', "cannot load absent.schema.json"),
            ('{"$ref": "defs.schema.json#/$defs/absent"}', "unresolvable $ref"),
        ):
            with self.subTest(text=text):
                with open(schema, "w") as f:
                    f.write(text)
                run = subprocess.run(
                    [sys.executable, "-I", "-B", os.path.join(HERE, "check.py"), self.tmp],
                    capture_output=True, text=True, check=False)
                self.assertEqual(run.returncode, 1, run.stderr)
                self.assertIn(reason, run.stdout)
                self.assertNotIn("Traceback", run.stdout + run.stderr)

    def test_valid_fixture_in_invalid_folder_fails(self):
        shutil.move(
            self.path("fixtures", "hub", "valid", "health--healthz.json"),
            self.path("fixtures", "hub", "invalid", "health--healthz.json"),
        )
        self.assertIn("invalid fixture passes health", " ".join(self.problems()))

    def test_unknown_schema_and_bad_names_fail(self):
        with open(self.path("fixtures", "hub", "valid", "nosuch--x.json"), "w") as f:
            f.write("{}")
        with open(self.path("fixtures", "hub", "valid", "noseparator.json"), "w") as f:
            f.write("{}")
        with open(self.path("fixtures", "hub", "loose--x.json"), "w") as f:
            f.write("{}")
        text = " ".join(self.problems())
        self.assertIn("unknown schema 'nosuch'", text)
        self.assertIn("name must be <schema>--<case>.json", text)
        self.assertIn("outside a valid/ or invalid/ folder", text)

    def test_unsupported_keyword_fails(self):
        p = self.path("docs", "api", "schemas", "health.schema.json")
        with open(p) as f:
            doc = json.load(f)
        doc["patternProperties"] = {"^x": {}}
        with open(p, "w") as f:
            json.dump(doc, f)
        self.assertIn("unsupported keyword 'patternProperties'", " ".join(self.problems()))

    def test_schema_without_valid_fixture_fails(self):
        for name in ("health--healthz.json", "health--readyz.json"):
            os.remove(self.path("fixtures", "hub", "valid", name))
        self.assertIn("schema health: no valid fixture", self.problems())

    def test_duplicate_key_in_valid_fixture_fails(self):
        with open(self.path("fixtures", "hub", "valid", "health--dup.json"), "w") as f:
            f.write('{"status":"ok","status":"ok"}')
        self.assertIn("not strict JSON", " ".join(self.problems()))

    def test_main_exit_codes(self):
        self.assertEqual(check.main(["check.py", self.tmp]), 0)
        os.remove(self.path("fixtures", "hub", "valid", "ingest-ok--reply.json"))
        self.assertEqual(check.main(["check.py", self.tmp]), 1)


class ValidatorTests(unittest.TestCase):
    def test_date_time_edges(self):
        ok = ["2026-06-14T07:00:00Z", "2026-06-14T08:00:00+01:00", "2026-06-14T08:00:00+0100",
              "2026-06-14T07:00:00.123Z", "2024-02-29T00:00:00-05:00"]
        bad = ["2026-06-14T07:00:00", "2026-06-14 07:00:00Z", "2026-02-30T00:00:00Z", "2026-06-14T24:00:00Z",
               "2026-06-14T07:60:00Z", "2026-06-14T07:00:00+19:00", "2026-06-14T07:00:00+01:60", "2026-6-14T07:00:00Z"]
        for v in ok:
            self.assertIsNone(check_format("date-time", v), v)
        for v in bad:
            self.assertIsNotNone(check_format("date-time", v), v)

    def test_offsets_stop_at_the_hubs_fourteen_hours(self):
        for v in ["2026-06-14T07:00:00+14:00", "2026-06-14T07:00:00-14:00", "2026-06-14T07:00:00+1400"]:
            self.assertIsNone(check_format("date-time", v), v)
        for v in ["2026-06-14T07:00:00+14:01", "2026-06-14T07:00:00-14:30", "2026-06-14T07:00:00+18:00",
                  "2026-06-14T07:00:00+1801"]:
            self.assertIsNotNone(check_format("date-time", v), v)

    def test_date_time_matches_the_whole_string_and_any_fraction(self):
        self.assertIsNone(check_format("date-time", "2026-06-14T07:00:00.1234567890Z"))
        for v in ["2026-06-14T07:00:00Z\n", "2026-06-14T07:00:00+01:00\n"]:
            self.assertIsNotNone(check_format("date-time", v), repr(v))
        self.assertIsNotNone(check_format("date", "2026-06-14\n"))
        self.assertIsNotNone(check_format("uuid", "3f2a6c1e-8d4b-4f7a-9c2e-5b1d0a7e6f43\n"))

    def test_both_the_local_date_and_the_utc_instant_stay_in_years_1_to_9999(self):
        for v in ["0001-01-01T00:00:00Z", "0001-01-01T14:00:00+14:00", "0001-01-01T00:00:00-14:00",
                  "9999-12-31T23:59:59.999Z", "9999-12-31T09:59:59.999-14:00", "9999-12-31T23:59:59.999+14:00"]:
            self.assertIsNone(check_format("date-time", v), v)
        for v in ["0000-12-31T23:00:00-05:00", "0001-01-01T13:59:59+14:00", "9999-12-31T10:00:00-14:00",
                  "10000-01-01T00:30:00+01:00", "0000-06-14T00:00:00Z"]:
            self.assertIsNotNone(check_format("date-time", v), v)

    def test_only_deletion_keys_may_lie_in_year_zero(self):
        v = Validator(os.path.join(ROOT, "docs", "api", "schemas"))
        keys = load("hub", "valid", "delete-keys--year-zero.json")
        self.assertEqual(v.errors(keys, "delete-keys.schema.json"), [])
        self.assertTrue(v.errors(load("hub", "invalid", "delete-keys--year-zero-bad-date.json"),
                                 "delete-keys.schema.json"))
        # The same instant as a new point, checked by the same validator afterwards, is refused.
        point = dict(load("watch", "valid", "point--watch-fix.json"), timestamp=keys["timestamps"][0])
        self.assertTrue(v.errors(point, "point.schema.json"))
        for schema_name in ("point.schema.json", "overland-batch.schema.json"):
            batch = point if schema_name.startswith("point") else load(
                "overland", "valid", "overland-batch--timestamp-long-fraction.json")
            if schema_name.startswith("overland"):
                batch["locations"][0]["properties"]["timestamp"] = keys["timestamps"][0]
            self.assertTrue(v.errors(batch, schema_name), schema_name)

    def test_legacy_key_dates_follow_the_integer_civil_rule(self):
        for v in ["0000-01-01T00:00:00Z", "0000-02-29T12:00:00Z", "0000-12-31T23:59:59.999Z", "2000-02-29T00:00:00.5Z",
                  "9999-12-31T23:59:59.999Z"]:
            self.assertIsNone(check_format("legacy-key-date-time", v), v)
        for v in ["0000-02-30T12:00:00Z", "0000-04-31T00:00:00Z", "0000-00-01T00:00:00Z", "0000-13-01T00:00:00Z",
                  "0000-01-00T00:00:00Z", "1900-02-29T00:00:00Z", "2026-02-29T00:00:00Z", "0000-01-01T24:00:00Z",
                  "0000-01-01T00:60:00Z", "0000-01-01T00:00:60Z", "0000-01-01T00:00:00+00:00",
                  "0000-01-01T00:00:00.1234Z", "0000-01-01t00:00:00z", "0000-01-01T00:00:00Z\n",
                  "10000-01-01T00:00:00Z"]:
            self.assertIsNotNone(check_format("legacy-key-date-time", v), repr(v))

    def test_the_definition_not_the_file_name_allows_year_zero(self):
        with tempfile.TemporaryDirectory() as tmp:
            shutil.copy(os.path.join(ROOT, "docs", "api", "schemas", "defs.schema.json"), tmp)
            for name, definition in (("other.schema.json", "legacy_key_timestamp"),
                                     ("delete-keys.schema.json", "utc_timestamp")):
                with open(os.path.join(tmp, name), "w") as f:
                    json.dump({"$ref": f"defs.schema.json#/$defs/{definition}"}, f)
            v = Validator(tmp)
            v.check_schema("other.schema.json")
            self.assertEqual(v.errors("0000-02-29T12:00:00Z", "other.schema.json"), [])
            self.assertTrue(v.errors("0000-02-29T12:00:00Z", "delete-keys.schema.json"))

    def test_forms_only_the_hub_takes_stay_outside_the_contract(self):
        for v in ["2026-06-14t07:00:00Z", "2026-06-14T07:00:00z", "2026-06-14T08:00:00+01"]:
            self.assertIsNotNone(check_format("date-time", v), v)

    def test_uniqueness_compares_numbers_by_value(self):
        with tempfile.TemporaryDirectory() as tmp:
            with open(os.path.join(tmp, "x.schema.json"), "w") as f:
                json.dump({"type": "array", "uniqueItems": True}, f)
            v = Validator(tmp)
            for same in ([1, 1.0], [0, -0.0], [{"a": "d", "t": 1}, {"t": 1.0, "a": "d"}], [[0], [-0.0]]):
                self.assertTrue(v.errors(same, "x.schema.json"), same)
            for distinct in ([1, True], [0, False], [1, "1"], [{"t": 1}, {"t": 2}], [[1, 2], [2, 1]], [None, 0]):
                self.assertEqual(v.errors(distinct, "x.schema.json"), [], distinct)

    def test_date_and_uuid(self):
        self.assertIsNone(check_format("date", "2026-06-14"))
        self.assertIsNotNone(check_format("date", "2026-06-31"))
        self.assertIsNone(check_format("uuid", "3f2a6c1e-8d4b-4f7a-9c2e-5b1d0a7e6f43"))
        self.assertIsNotNone(check_format("uuid", "3f2a6c1e8d4b4f7a9c2e5b1d0a7e6f43"))

    def test_booleans_are_not_numbers(self):
        v = Validator(os.path.join(ROOT, "docs", "api", "schemas"))
        self.assertTrue(v.errors({"deleted": True}, "deleted.schema.json"))
        self.assertFalse(v.errors({"deleted": 3}, "deleted.schema.json"))

    def test_nan_literal_rejected(self):
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            f.write('{"deleted": NaN}')
        try:
            with self.assertRaises(ValueError):
                strict_load(f.name)
        finally:
            os.remove(f.name)

    def test_broken_ref_rejected(self):
        tmp = tempfile.mkdtemp()
        try:
            with open(os.path.join(tmp, "x.schema.json"), "w") as f:
                json.dump({"$ref": "defs.schema.json#/$defs/nothing"}, f)
            with open(os.path.join(tmp, "defs.schema.json"), "w") as f:
                json.dump({"$defs": {}}, f)
            with self.assertRaises(SchemaError):
                Validator(tmp).check_schema("x.schema.json")
        finally:
            shutil.rmtree(tmp)


class HistoryFixtureTests(unittest.TestCase):
    def setUp(self):
        self.zone = load("history", "valid", "zones--zone-day.json")["zones"][0]
        self.deleted = load("history", "valid", "delete-area--detour-circle.json")
        self.detail = load("history", "valid", "day-detail--zone-day.json")

    def test_fixtures_match_the_scenario(self):
        self.assertEqual(make_history.main(["make_history.py", "--check"]), 0)


class SwiftConstantsTests(unittest.TestCase):
    """Sources/TrackexCore/Seams/Contract.swift carries the same numbers as reference.py."""

    def setUp(self):
        import re

        with open(os.path.join(ROOT, "Sources", "TrackexCore", "Seams", "Contract.swift"), encoding="utf-8") as f:
            text = f.read()
        self.values = {}
        for name, raw in re.findall(r"static let (\w+)(?::[^=]+)?= ([^\n]+)", text):
            self.values[name] = raw.strip()

    def number(self, name):
        return float(self.values[name].replace("_", ""))

    def test_constants_match_reference(self):
        tol = [float(x) for x in self.values["simplificationTolerancesMetres"].strip("[]").split(",")]
        self.assertEqual(tuple(tol), ref.TOLERANCES_M)
        self.assertEqual(self.number("keepMarginMetres"), ref.KEEP_MARGIN_M)
        self.assertEqual(self.number("segmentGapSeconds"), ref.SEGMENT_GAP_S)
        self.assertEqual(self.number("sourceOverlapSeconds"), ref.OVERLAP_GAP_S)
        self.assertEqual(self.number("visitRadiusMetres"), ref.VISIT_RADIUS_M)
        self.assertEqual(self.number("rimToleranceMetres"), ref.RIM_TOLERANCE_M)
        self.assertEqual(self.number("earthRadiusMetres"), ref.EARTH_RADIUS_M)

    def test_watch_sequence_cap_matches_reference_and_leaves_headroom(self):
        import re

        cap = re.fullmatch(
            r"Int\(clamping:\s*min\(Int64\(([0-9_]+)\),\s*Int64\(Int\.max\)\s*-\s*1\)\)",
            self.values["maxWatchSeq"],
        )
        self.assertIsNotNone(cap, "Swift must cap the sequence below the platform Int limit")
        self.assertEqual(int(cap.group(1).replace("_", "")), ref.MAX_WATCH_SEQ)


if __name__ == "__main__":
    unittest.main()
