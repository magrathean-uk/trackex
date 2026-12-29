"""Tests for the contract checker, the schema validator and the fixture semantics."""
import json
from datetime import datetime
import math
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
    def test_repository_passes(self):
        problems, counts = check.check(ROOT)
        self.assertEqual(problems, [])
        self.assertGreater(counts["valid"], 0)
        self.assertGreater(counts["invalid"], 0)

    def test_invalid_fixture_in_valid_folder_fails(self):
        src = self.path("fixtures", "overland", "invalid", "overland-batch--latitude-out-of-range.json")
        dst = self.path("fixtures", "overland", "valid", "overland-batch--latitude-out-of-range.json")
        shutil.move(src, dst)
        problems = self.problems()
        self.assertEqual(len(problems), 1, problems)
        self.assertIn("valid/overland-batch--latitude-out-of-range.json: invalid against overland-batch", problems[0])

    def move_invalid_to_valid(self):
        """Move every invalid fixture into its area's valid folder; return the new relative paths."""
        moved = set()
        for area in ("overland", "watch", "hub", "geometry"):
            folder = self.path("fixtures", area, "invalid")
            for name in os.listdir(folder):
                rel = os.path.join("fixtures", area, "valid", name)
                self.assertFalse(os.path.exists(self.path(rel)), rel)
                shutil.move(os.path.join(folder, name), self.path(rel))
                moved.add(rel)
        return moved

    def rejected_paths(self):
        return {p.split(": ", 1)[0] for p in self.problems()}

    def test_every_invalid_fixture_fails_when_moved_to_valid(self):
        moved = self.move_invalid_to_valid()
        self.assertGreater(len(moved), 0)
        self.assertEqual(self.rejected_paths(), moved)

    def test_a_valid_body_among_the_invalid_ones_is_noticed(self):
        substitute = os.path.join("fixtures", "hub", "invalid", "delete-keys--year-zero-bad-date.json")
        shutil.copy(self.path("fixtures", "hub", "valid", "delete-keys--year-zero.json"), self.path(substitute))
        moved = self.move_invalid_to_valid()
        self.assertEqual(moved - self.rejected_paths(), {substitute.replace("invalid", "valid", 1)})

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

    def test_paired_fixtures_hold_the_fourteen_hour_offsets(self):
        v = Validator(os.path.join(ROOT, "docs", "api", "schemas"))
        accepted = load("overland", "valid", "overland-batch--accepted-offsets.json")
        self.assertEqual(v.errors(accepted, "overland-batch.schema.json"), [])
        stamps = [f["properties"]["timestamp"] for f in accepted["locations"]]
        self.assertEqual(
            [ref.format_utc(ref.parse_utc(t)) for t in stamps],
            ["2026-06-14T07:00:00Z", "2026-06-14T07:00:01Z", "2026-06-14T07:00:02Z", "2026-06-14T07:00:03.999Z"])
        self.assertEqual([t[-6:] for t in stamps[:2]], ["+14:00", "-14:00"])
        late = load("overland", "invalid", "overland-batch--late-offset.json")
        self.assertTrue(late["locations"][0]["properties"]["timestamp"].endswith("+14:01"))
        errors = v.errors(late, "overland-batch.schema.json")
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("offset out of range", errors[0])

    def test_forms_only_the_hub_takes_stay_outside_the_contract(self):
        for v in ["2026-06-14t07:00:00Z", "2026-06-14T07:00:00z", "2026-06-14T08:00:00+01"]:
            self.assertIsNotNone(check_format("date-time", v), v)

    def test_utc_timestamps_keep_their_own_form(self):
        v = Validator(os.path.join(ROOT, "docs", "api", "schemas"))
        keys = load("hub", "valid", "delete-keys--year-zero.json")
        for ts in ("2026-06-14T07:00:00.1234Z", "2026-06-14T07:00:00+00:00", "2026-06-14T07:00:00Z\n"):
            self.assertTrue(v.errors(dict(keys, timestamps=[ts]), "delete-keys.schema.json"), repr(ts))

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


def chord_gap(a, b, circle, samples=50):
    """Smallest haversine gap between the chord a-b and the circle rim (negative: enters)."""
    worst = math.inf
    for i in range(samples + 1):
        t = i / samples
        p = {"lat": a[1] + (b[1] - a[1]) * t, "lon": a[0] + (b[0] - a[0]) * t}
        worst = min(worst, ref.haversine_m(p, circle) - circle["radius_m"])
    return worst


class FractionTests(unittest.TestCase):
    """The hub keeps the first three fraction digits and drops the rest, whatever their length."""

    def test_long_fractions_truncate_to_milliseconds(self):
        whole = ref.epoch_ms({"timestamp": "2026-06-14T07:00:00Z"})
        self.assertEqual(ref.epoch_ms({"timestamp": "2026-06-14T07:00:00.1239999Z"}), whole + 123)
        self.assertEqual(ref.epoch_ms({"timestamp": "2026-06-14T07:00:00.123999Z"}), whole + 123)
        self.assertEqual(ref.epoch_ms({"timestamp": "2026-06-14T07:00:00.0009Z"}), whole)
        self.assertEqual(ref.epoch_ms({"timestamp": "2026-06-14T07:00:00.5Z"}), whole + 500)
        self.assertEqual(ref.epoch_ms({"timestamp": "2026-06-14T07:00:00.123456789+01:00"}), whole - 3_600_000 + 123)


class CalendarTests(unittest.TestCase):
    def test_the_long_fraction_fixture_truncates(self):
        batch = load("overland", "valid", "overland-batch--timestamp-long-fraction.json")
        stamps = [f["properties"]["timestamp"] for f in batch["locations"]]
        self.assertEqual(
            [ref.format_utc(ref.parse_utc(t)) for t in stamps],
            ["0001-01-01T00:00:00Z", "0001-01-01T14:00:00.001Z", "2026-06-14T07:00:00.123Z",
             "9999-12-31T23:59:59.999Z", "9999-12-31T09:59:59.999Z"])

    def test_early_years_are_written_with_four_digits(self):
        for year in ("0001", "0999", "1000"):
            ts = f"{year}-06-14T07:00:00.250Z"
            self.assertEqual(ref.format_utc(ref.parse_utc(ts)), ts)
            self.assertEqual(ref.day_key({"timestamp": ts, "utc_offset_min": 0}), f"{year}-06-14")

    def test_a_year_zero_key_removes_the_point_an_older_hub_stored(self):
        keys = load("hub", "valid", "delete-keys--year-zero.json")
        stored = {"timestamp": keys["timestamps"][0], "source": "gpx", "device_id": ref.IMPORT_DEVICE_ID,
                  "import_run": keys["run"], "break_before": False}
        remaining, deleted, kept, tombstones = ref.delete_keys([stored], "gpx", keys["run"], keys["timestamps"])
        self.assertEqual((remaining, deleted, kept), ([], 1, 0))
        self.assertEqual(tombstones, {(ref.IMPORT_DEVICE_ID, ref.legacy_key_ms("0000-02-29T12:00:00Z"), "gpx")})
        # 0000-03-01 is the day after the leap day, 306 days before 0001-01-01.
        self.assertEqual(ref.legacy_key_ms("0000-03-01T00:00:00Z"), ref.MIN_INSTANT_MS - 306 * 86_400_000)
        self.assertEqual(ref.legacy_key_ms("2026-06-14T07:00:00.5Z"),
                         ref.epoch_ms({"timestamp": "2026-06-14T07:00:00.5Z"}))
        bad = load("hub", "invalid", "delete-keys--year-zero-bad-date.json")
        with self.assertRaises(ValueError):
            ref.delete_keys([], "gpx", bad["run"], bad["timestamps"])

    def test_generation_parses_each_timestamp_once(self):
        ref.parse_utc.cache_clear()
        built = make_history.build()
        info = ref.parse_utc.cache_info()
        self.assertGreater(info.hits, 10 * info.misses)
        self.assertLessEqual(info.currsize, info.maxsize)
        self.assertIsNotNone(info.maxsize)
        self.assertEqual(make_history.build(), built)

    def test_body_deadlines_match_the_hub_and_the_document(self):
        with open(os.path.join(ROOT, "hub", "src", "api", "mod.rs"), encoding="utf-8") as f:
            found = re.search(r"idle: Duration::from_secs\((\d+)\),\s*total: Duration::from_secs\((\d+)\)", f.read())
        self.assertIsNotNone(found)
        deadlines = (ref.BODY_IDLE_DEADLINE_S, ref.BODY_TOTAL_DEADLINE_S)
        self.assertEqual(tuple(int(g) for g in found.groups()), deadlines)
        with open(os.path.join(ROOT, "docs", "api", "hub-v1.md"), encoding="utf-8") as f:
            self.assertIn("| Body read deadline | %d s without a new byte, %d s in all |" % deadlines, f.read())


class HistoryFixtureTests(unittest.TestCase):
    def setUp(self):
        self.zone = load("history", "valid", "zones--zone-day.json")["zones"][0]
        self.deleted = load("history", "valid", "delete-area--detour-circle.json")
        self.detail = load("history", "valid", "day-detail--zone-day.json")

    def test_fixtures_match_the_scenario(self):
        self.assertEqual(make_history.main(["make_history.py", "--check"]), 0)

    def test_no_line_enters_a_circle_or_crosses_a_break(self):
        points = self.detail["points"]
        breaks = {(p["lon"], p["lat"]) for p in points if p["break_before"]}
        for level in (0, 3):
            track = load("history", "valid", f"tracks--zone-day-level{level}.json")
            lines = track["features"][0]["geometry"]["coordinates"]
            self.assertEqual(len(lines), 5)
            for line in lines:
                self.assertTrue(all(tuple(v) not in breaks for v in line[1:]), "a line joins across a break")
                for a, b in zip(line, line[1:]):
                    for c in (self.zone, self.deleted):
                        self.assertGreater(chord_gap(a, b, c), -ref.RIM_TOLERANCE_M, f"level {level} chord enters a circle")

    def test_a_day_maximum_leaves_out_implausible_speeds(self):
        """The hub treats a point speed above 340 m/s as unknown; 340 itself and the speeds below count."""
        base = [dict(p, device_id="fixture-phone") for p in self.detail["points"]
                if p["event"] not in ("arrived", "left")]
        day = ref.by_day(base)["2026-06-14"]
        for speed, want in ((340.0, 340.0), (339.99, 339.99), (340.01, None), (5000.0, None)):
            same = [dict(p, speed=speed) for p in day]
            self.assertEqual(ref.day_summary("x", same)["max_speed_mps"], want, speed)
        mixed = [dict(p, speed=5000.0 if i == 2 else 3.0) for i, p in enumerate(day)]
        self.assertEqual(ref.day_summary("x", mixed)["max_speed_mps"], 3.0)

    def test_detour_needs_the_keep_flags(self):
        """Without keep points, the level 3 chord of the detour segment would cross the deleted circle."""
        days = ref.by_day([dict(p, device_id="fixture-phone") for p in self.detail["points"]])
        left = [p for p in days["2026-06-14"] if p["event"] == "left"][0]
        detour = [s for s in ref.segments(days["2026-06-14"]) if ref.epoch_ms(s[0]) > ref.epoch_ms(left)][0]
        bare = [dict(p, keep=False) for p in detour]
        line = [[p["lon"], p["lat"]] for p in ref.simplify(bare, 3)]
        self.assertTrue(any(chord_gap(a, b, self.deleted) < 0 for a, b in zip(line, line[1:])))
        raw = [[p["lon"], p["lat"]] for p in detour]
        self.assertTrue(all(chord_gap(a, b, self.deleted) > ref.KEEP_MARGIN_M for a, b in zip(raw[:8], raw[1:8])))
        self.assertTrue(all(chord_gap(a, b, self.deleted) > 0 for a, b in zip(raw, raw[1:])))

    def test_deletion_effects(self):
        batch = load("history", "valid", "overland-batch--zone-day.json")["locations"]
        inside = [
            f for f in batch
            if ref.haversine_m({"lat": f["geometry"]["coordinates"][1], "lon": f["geometry"]["coordinates"][0]}, self.deleted)
            < self.deleted["radius_m"]
        ]
        self.assertEqual(len(inside), load("history", "valid", "deleted--detour-circle.json")["deleted"])
        self.assertEqual(len(batch) - len(inside), len(self.detail["points"]))
        self.assertTrue(all(ref.point_circle_gap(p, self.deleted) >= 0 for p in self.detail["points"]))
        self.assertEqual(sum(p["break_before"] for p in self.detail["points"]), 2)
        days = load("history", "valid", "days--zone-day.json")["days"]
        self.assertEqual(days[0]["point_count"], len(self.detail["points"]))

    def test_visit_points_are_counted_but_never_drawn_or_measured(self):
        visits = [p for p in self.detail["points"] if p["event"] is not None]
        self.assertEqual([p["event"] for p in visits], ["arrived", "left"])
        segs = ref.segments(self.detail["points"])
        self.assertFalse(any(p["event"] for s in segs for p in s))
        # Each visit point ends the segment before it: the walk to the stop and the walk on from it.
        arrived, left = (ref.epoch_ms(p) for p in visits)
        self.assertTrue(any(ref.epoch_ms(s[-1]) < arrived and ref.epoch_ms(s[-1]) > arrived - 60_000 for s in segs))
        self.assertTrue(any(ref.epoch_ms(s[0]) > left and ref.epoch_ms(s[0]) < left + 60_000 for s in segs))
        for level in (0, 3):
            track = load("history", "valid", f"tracks--zone-day-level{level}.json")["features"][0]
            drawn = [tuple(v) for line in track["geometry"]["coordinates"] for v in line]
            # The visit points share a spot with no other point, so a drawn vertex there is one of them.
            self.assertFalse(any((p["lon"], p["lat"]) in drawn for p in visits))
        day = load("history", "valid", "days--zone-day.json")["days"][0]
        self.assertEqual(day["point_count"], len(self.detail["points"]))
        # Leaving the stop markers in would add their 100 m and 20 s on each side.
        with_markers = [dict(p, event=None) for p in self.detail["points"]]
        self.assertAlmostEqual(ref.day_summary("x", with_markers)["distance_m"] - day["distance_m"], 200.0, delta=0.2)

    def test_health_points_are_counted_but_not_drawn(self):
        health = [p for p in self.detail["points"] if p["source"] == "health"]
        self.assertEqual(len(health), 3)
        track = load("history", "valid", "tracks--zone-day-level0.json")["features"][0]
        drawn = {tuple(v) for line in track["geometry"]["coordinates"] for v in line}
        self.assertFalse(any((p["lon"], p["lat"]) in drawn for p in health))
        self.assertEqual({line["source"] for line in track["properties"]["lines"]}, {"phone"})


class RulesDayTests(unittest.TestCase):
    """The rules day against figures worked out by hand from its scenario (`make_history.rules_scenario`)."""

    def setUp(self):
        self.points = load("history", "valid", "day-detail--rules-day.json")["points"]
        self.segments = ref.segments(self.points)

    def test_each_rule_ends_a_line_where_the_scenario_says(self):
        self.assertEqual(
            [(s[0]["source"], len(s)) for s in self.segments],
            [
                ("phone", 7),  # up to the gap of 600.001 s; the gap of exactly 600 s is inside
                ("phone", 2),  # up to the arrival
                ("phone", 2),  # from the departure to the stray fix
                ("phone", 1),  # the stray fix
                ("phone", 3),  # with the edge at 339.5 m/s
                ("phone", 2),  # after the edge at 340.5 m/s, up to the other phone at the same instant
                ("phone", 1),  # the other phone
                ("phone", 2),
                ("watch", 3),  # the fix exactly 120 s after the phone's last one is hidden
                ("gpx", 2),
                ("timeline", 1),
                ("gpx", 2),  # Overland stays hidden
            ],
        )

    def test_the_day_figures_count_the_lines_alone(self):
        day = load("history", "valid", "days--rules-day.json")["days"][0]
        self.assertAlmostEqual(day["distance_m"], 600 + 100 + 100 + 6890 + 100 + 100 + 200 + 100 + 100, delta=0.2)
        # 680.25 s in the first line, then 20, 20, 40, 20, 20, 40, 20 and 20 s: 880.25 s, rounded down.
        self.assertEqual(day["duration_s"], 880)
        self.assertEqual(day["max_speed_mps"], 339.5)
        self.assertEqual(day["point_count"], len(self.points))

    def test_without_the_jump_rule_the_stray_fix_would_add_its_way_there_and_back(self):
        i = next(i for i, p in enumerate(self.points) if p["lat"] > 50.4)
        self.assertTrue(ref.is_jump(self.points[i - 1], self.points[i]))
        self.assertTrue(ref.is_jump(self.points[i], self.points[i + 1]))
        self.assertGreater(ref.segment_distance(self.points[i - 1:i + 2]), 99_000)


class DeleteAreaTests(unittest.TestCase):
    @staticmethod
    def fix(ts, offset, x, y):
        lat, lon = ref.unproject(50.0, 10.0, x, y)
        return {"timestamp": ts, "utc_offset_min": offset, "lat": lat, "lon": lon, "source": "phone",
                "device_id": "d", "event": None, "break_before": False, "keep": False}

    def test_an_antimeridian_edge_breaks_in_either_order(self):
        """Round 2 review: a short edge across the antimeridian by the pole, 142 m from a 150 m
        circle's centre, must break whichever end comes first, so tracks and the summary drop it."""
        circle = {"lat": 89.99, "lon": 0.0, "radius_m": 150.0}
        ends = [(89.98, 179.9995), (89.99136, -0.002)]
        for order in (ends, ends[::-1]):
            points = []
            for k, (lat, lon) in enumerate(order):
                p = self.fix(f"2026-06-14T23:3{k * 5}:00Z", 0, 0, 0)
                p.update(lat=lat, lon=lon, source="gpx", speed=1.0)
                points.append(p)
            remaining, deleted = ref.delete_area(points, circle)
            self.assertEqual(deleted, 0)
            day = ref.by_day(remaining)["2026-06-14"]
            self.assertTrue(all(len(s) < 2 for s in ref.segments(day)), order)
            summary = ref.day_summary("2026-06-14", day)
            self.assertEqual((summary["distance_m"], summary["duration_s"]), (0.0, 0), order)

    def test_a_same_day_edge_split_by_another_days_fix_breaks(self):
        """Issue #113: in source order a fix of the next local day lies between two fixes of
        2026-06-14, so neither checked edge meets the circle, yet the day joins them through it."""
        circle = {"lat": 50.0, "lon": 10.0, "radius_m": 100.0}
        points = [self.fix("2026-06-14T23:30:00Z", 0, -300, 0), self.fix("2026-06-14T23:30:10Z", 60, 0, 500),
                  self.fix("2026-06-14T23:30:20Z", 0, 300, 0)]
        remaining, deleted = ref.delete_area(points, circle)
        self.assertEqual(deleted, 0)
        day = ref.by_day(remaining)["2026-06-14"]
        for seg in ref.segments(day):
            for a, b in zip(seg, seg[1:]):
                self.assertGreaterEqual(ref.edge_circle_gap(a, b, circle), 0)
        self.assertEqual([p["break_before"] for p in day], [False, True])

    def test_a_pair_split_only_by_another_source_breaks(self):
        """Review round 2: a Health fix between the two phone fixes keeps them apart only until
        its import is undone, so the purge must judge their edge too."""
        circle = {"lat": 50.0, "lon": 10.0, "radius_m": 100.0}
        health = dict(self.fix("2026-06-14T23:33:20Z", 0, 0, 500), source="health", device_id="import")
        points = [self.fix("2026-06-14T23:30:00Z", 0, -300, 0), self.fix("2026-06-14T23:33:20Z", 60, 0, 500),
                  self.fix("2026-06-14T23:36:40Z", 0, 300, 0), health]
        remaining, _ = ref.delete_area(points, circle)
        phone = [p for p in ref.by_day(remaining)["2026-06-14"] if p["source"] == "phone"]
        self.assertEqual([p["break_before"] for p in phone], [False, True])

    def test_an_earlier_tombstone_keeps_the_pair_apart(self):
        """A tombstone already recorded between the two same-day fixes splits them, so the purge
        leaves the later fix without a break."""
        circle = {"lat": 50.0, "lon": 10.0, "radius_m": 100.0}
        points = [self.fix("2026-06-14T23:30:00Z", 0, -300, 0), self.fix("2026-06-14T23:30:10Z", 60, 0, 500),
                  self.fix("2026-06-14T23:30:20Z", 0, 300, 0)]
        earlier = [("d", ref.epoch_ms({"timestamp": "2026-06-14T23:30:15Z"}), "phone")]
        remaining, _ = ref.delete_area(points, circle, earlier)
        day = ref.by_day(remaining)["2026-06-14"]
        self.assertEqual([p["break_before"] for p in day], [False, False])

    def test_a_cutoff_leaves_the_edges_of_later_points(self):
        """A deletion sent again with a cutoff removes and judges only what was recorded before it. A
        route recorded through the area since keeps its edges and flags; its first point breaks,
        because it directly follows a removed one."""
        circle = {"lat": 50.0, "lon": 10.0, "radius_m": 100.0}
        track = lambda hour: [self.fix(f"2026-06-14T{hour}:00:{k * 10:02d}Z", 0, x, 0)
                              for k, x in enumerate((-300, -20, 20, 300))]
        crossing = [self.fix("2026-06-14T09:00:00Z", 0, -300, 0), self.fix("2026-06-14T09:00:10Z", 0, 300, 0)]
        inside = self.fix("2026-06-14T10:00:00Z", 0, 0, 0)
        later = track(12)
        before_ms = ref.epoch_ms(later[0])
        remaining, deleted = ref.delete_area(crossing + [inside] + later, circle, (), before_ms)
        self.assertEqual(deleted, 1)
        self.assertEqual([p["break_before"] for p in remaining], [False, True, True, False, False, False])
        self.assertEqual([p["keep"] for p in remaining], [True, True, False, False, False, False])
        self.assertEqual([len(s) for s in ref.segments(remaining)], [1, 1, 4])
        # Without the cutoff the later route loses its middle as before.
        remaining, deleted = ref.delete_area(track(12), circle)
        self.assertEqual((deleted, len(remaining)), (2, 2))

    def test_late_fixes_across_a_purged_run_break(self):
        """Issue #270: the purge keeps no circle, only the time run it removed per install, so two
        late Watch fixes outside the circle but inside that run are never joined (the tombstones lie
        outside the pair); another install's fixes inside the run stay, since they hold no run boundary."""
        circle = {"lat": 50.0, "lon": 10.0, "radius_m": 100.0}
        watch = lambda ts, x: dict(self.fix(ts, 0, x, 0), source="watch")
        points = [watch("2026-06-14T10:00:00Z", -300), watch("2026-06-14T10:00:10Z", -20),
                  watch("2026-06-14T10:00:12Z", 20), watch("2026-06-14T10:00:20Z", 300)]
        runs = ref.purged_runs(points, circle)
        self.assertEqual(runs, [("d", ref.epoch_ms(points[1]), ref.epoch_ms(points[2]))])
        remaining, deleted = ref.delete_area(points, circle)
        tombstones = [("d", ref.epoch_ms(p), "watch") for p in points[1:3]]
        self.assertEqual(deleted, 2)
        late = [watch("2026-06-14T10:00:11Z", -150), watch("2026-06-14T10:00:11.500Z", 150)]
        self.assertEqual(len(ref.segments(late, tombstones)), 1)
        self.assertEqual(len(ref.segments(late, tombstones, runs)), 2)
        other = [dict(p, device_id="other") for p in late]
        self.assertEqual(len(ref.segments(other, tombstones, runs)), 1)

    def test_a_long_purged_run_keeps_another_installs_route_inside_it(self):
        """A phone logging for hours inside the circle leaves one hours-long run; a Watch-only route
        of another install inside that window stays whole, since no edge reaches a run boundary."""
        circle = {"lat": 50.0, "lon": 10.0, "radius_m": 100.0}
        phone = [self.fix(f"2026-06-14T{10 + m // 60:02d}:{m % 60:02d}:00Z", 0, 0, 0) for m in range(0, 181, 5)]
        runs = ref.purged_runs(phone, circle)
        self.assertEqual(runs, [("d", ref.epoch_ms(phone[0]), ref.epoch_ms(phone[-1]))])
        watch = [dict(self.fix(f"2026-06-14T11:00:{s:02d}Z", 0, 5000 + s, 0), source="watch", device_id="w")
                 for s in range(0, 60, 10)]
        self.assertEqual(len(ref.segments(watch, (), runs)), 1)

    def test_another_installs_edge_breaks_only_across_a_run_boundary(self):
        """An edge of another install breaks where it spans a short run, starts before it and ends
        inside, or starts inside and ends after; one inside the run stays, while the run's own
        install breaks there as before."""
        run = [("d", ref.epoch_ms({"timestamp": "2026-06-14T10:00:10Z"}),
                ref.epoch_ms({"timestamp": "2026-06-14T10:00:12Z"}))]
        pair = lambda device, a, b: [dict(self.fix(f"2026-06-14T10:00:{a}Z", 0, -150, 0), source="watch",
                                          device_id=device),
                                     dict(self.fix(f"2026-06-14T10:00:{b}Z", 0, 150, 0), source="watch",
                                          device_id=device)]
        for case, edge, broken in [("spans", pair("w", "05", "15"), True),
                                   ("ends-inside", pair("w", "05", "11"), True),
                                   ("starts-inside", pair("w", "11", "15"), True),
                                   ("inside", pair("w", "10.500", "11.500"), False),
                                   ("own-install-inside", pair("d", "10.500", "11.500"), True)]:
            self.assertEqual(len(ref.segments(edge, (), run)), 2 if broken else 1, case)

    def test_purged_runs_are_short_and_contiguous(self):
        """A run ends at the first remaining point of its source (any install) and never joins two
        removed points more than 600 s apart: removed fixes months apart are two one-point runs, and
        a route between them stays whole."""
        circle = {"lat": 50.0, "lon": 10.0, "radius_m": 100.0}
        points = [self.fix("2026-03-01T10:00:00Z", 0, -300, 0), self.fix("2026-03-01T10:00:10Z", 0, 0, 0),
                  dict(self.fix("2026-03-01T10:00:15Z", 0, 300, 0), device_id="e"),
                  self.fix("2026-03-01T10:00:20Z", 0, 10, 0), self.fix("2026-03-01T10:10:21Z", 0, 0, 10),
                  self.fix("2026-06-01T10:00:00Z", 0, 0, 0), self.fix("2026-06-01T10:00:10Z", 0, 300, 0)]
        ms = lambda i: ref.epoch_ms(points[i])
        self.assertEqual(ref.purged_runs(points, circle),
                         [("d", ms(1), ms(1)), ("d", ms(3), ms(3)), ("d", ms(4), ms(4)), ("d", ms(5), ms(5))])
        watch = [dict(self.fix(f"2026-04-15T12:00:{s:02d}Z", 0, 5000 + s, 0), source="watch") for s in (0, 10, 20)]
        self.assertEqual(len(ref.segments(watch, (), ref.purged_runs(points, circle))), 1)

    def test_a_watch_privacy_gap_breaks_across_local_days(self):
        """HUB-08: the gap's first later Watch fix falls on the next local day (UTC offset), yet the
        same-day edge after the gap must not be drawn either."""
        watch = lambda ts, offset, x: dict(self.fix(ts, offset, x, 0), source="watch", device_id="watch-a")
        before = watch("2026-06-14T21:00:00Z", 120, 0)
        successor = watch("2026-06-14T21:01:00Z", 180, 10)
        same_day = watch("2026-06-14T21:02:00Z", 120, 20)
        points = [before, successor, same_day]
        self.assertEqual([ref.day_key(p) for p in points], ["2026-06-14", "2026-06-15", "2026-06-14"])
        gap = ("watch-a", ref.epoch_ms(before) + 1)
        broken = ref.watch_gap_breaks(points, [gap, gap])
        self.assertEqual([p["break_before"] for p in broken], [False, True, True])
        self.assertEqual([p["break_before"] for p in points], [False, False, False])
        self.assertEqual(len(ref.segments(ref.by_day(broken)["2026-06-14"])), 2)

    def test_watch_gap_breaks_do_not_depend_on_arrival_order(self):
        """A nearer successor that arrives later takes the break from the one that had it."""
        def watch(ts, device, x, **fields):
            return dict(self.fix(ts, 0, x, 0), source="watch", device_id=device, speed=1.0, **fields)

        points = [watch(f"2026-06-{day}T10:0{minute}:00Z", device, 10 * minute)
                  for device in ("watch-a", "watch-b") for day in (14, 15) for minute in (0, 1, 2)]
        points.append(watch("2026-06-15T10:03:00Z", "watch-a", 30, break_before=True))
        gaps = [(d, ref.epoch_ms({"timestamp": "2026-06-14T10:00:30Z"})) for d in ("watch-a", "watch-b")]

        def result(broken):
            ordered = sorted(broken, key=ref.sort_key)
            days = ref.by_day(ordered)
            return ([(p["device_id"], p["timestamp"], p["break_before"]) for p in ordered],
                    {day: ref.day_summary(day, pts) for day, pts in days.items()})

        fresh = result(ref.watch_gap_breaks(points, gaps))
        self.assertEqual([(d, t[8:16]) for d, t, b in fresh[0] if b],
                         [("watch-a", "14T10:01"), ("watch-b", "14T10:01"), ("watch-a", "15T10:03")])
        self.assertEqual(result(ref.watch_gap_breaks(points[::-1], gaps)), fresh)
        # The farthest points arrive first; every derivation reads the stored points again.
        stored = []
        for p in sorted(points, key=ref.sort_key, reverse=True):
            stored.append(p)
            broken = ref.watch_gap_breaks(stored, gaps)
        self.assertEqual(result(broken), fresh)

    def test_timestamps_outside_years_0001_to_9999_are_refused(self):
        self.assertTrue(ref.instant_in_range(ref.MIN_INSTANT_MS))
        self.assertTrue(ref.instant_in_range(ref.MAX_INSTANT_MS))
        self.assertFalse(ref.instant_in_range(ref.MIN_INSTANT_MS - 1))
        self.assertFalse(ref.instant_in_range(ref.MAX_INSTANT_MS + 1))
        self.assertEqual(ref.epoch_ms({"timestamp": "0001-01-01T00:00:00Z"}), ref.MIN_INSTANT_MS)
        self.assertEqual(ref.epoch_ms({"timestamp": "9999-12-31T23:59:59.999Z"}), ref.MAX_INSTANT_MS)
        # The first hour of year 1 is still the year before on a clock an hour west.
        self.assertFalse(ref.instant_in_range(ref.MIN_INSTANT_MS, -60))
        self.assertTrue(ref.instant_in_range(ref.MIN_INSTANT_MS, 60))
        self.assertTrue(ref.instant_in_range(ref.MIN_INSTANT_MS + 3_600_000, -60))


class SimplifyTests(unittest.TestCase):
    def test_coarse_levels_keep_a_sharp_corner_within_their_tolerance(self):
        """M6 curve guard: a corner 40 m off its chord is within the level 3 tolerance (60 m) but
        turns 77 degrees, so it stays; a gentle bend 40 m off a 1 km chord is still dropped."""
        def at(x, y):
            lat, lon = ref.unproject(50.0, 10.0, x, y)
            return {"lat": lat, "lon": lon, "keep": False}

        # Level 3 (60 m) at 40 m off, level 2 (25 m) at 20 m off: both turn 77 degrees.
        for level, off in ((3, 40.0), (2, 20.0)):
            sharp = [at(0, 0), at(1.25 * off, off), at(2.5 * off, 0)]
            gentle = [at(0, 0), at(500, off), at(1000, 0)]
            self.assertEqual(len(ref.simplify(sharp, level)), 3, f"level {level}")
            self.assertEqual(len(ref.simplify(gentle, level)), 2, f"level {level}")
        # Jitter under half the tolerance turns sharply but is dropped.
        self.assertEqual(len(ref.simplify([at(0, 0), at(5, 20), at(10, 0)], 3)), 2)

    def test_the_curve_guard_weighs_every_qualifying_point(self):
        """A gentle bulge 55 m off the chord turns 31 degrees; a sharp corner 40 m off it turns 69
        degrees. Level 3 keeps the corner although the bulge is farther."""
        def at(x, y):
            lat, lon = ref.unproject(50.0, 10.0, x, y)
            return {"lat": lat, "lon": lon, "keep": False}
        seg = [at(0, 0), at(200, 55), at(380, 40), at(400, 0)]
        self.assertIn(seg[2], ref.simplify(seg, 3))

    def test_coarse_levels_cap_their_chord_length(self):
        """M6 hop cap: a straight 3 km route sampled every 50 m keeps no chord over 1 km at level 1,
        2 km at level 2 and 4 km at level 3."""
        def at(y):
            lat, lon = ref.unproject(50.0, 10.0, 0, y)
            return {"lat": lat, "lon": lon, "keep": False}

        seg = [at(i * 50.0) for i in range(61)]
        for level in range(1, 4):
            line = ref.simplify(seg, level)
            longest = max(ref.haversine_m(a, b) for a, b in zip(line, line[1:]))
            self.assertLessEqual(longest, ref.MAX_HOP_M[level], f"level {level}")
        self.assertEqual(len(ref.simplify(seg, 3)), 2)
        self.assertGreater(len(ref.simplify(seg, 1)), 3)

    def test_a_bend_round_a_circle_far_south_of_the_segment_start_is_kept(self):
        """Issue #122: a flight south from 80 degrees north, then a bend 130 m east round a 50 m
        circle at 50 degrees north. No raw edge is within KEEP_MARGIN_M, so nothing is forced; the
        bend must still be kept at every level, or the chord crosses the circle."""
        circle = {"lat": 50.0, "lon": 10.0, "radius_m": 50.0}

        def at(x, y):
            lat, lon = ref.unproject(50.0, 10.0, x, y)
            return {"lat": lat, "lon": lon, "keep": False}

        seg = [at(0, k * 15000.0) for k in range(220, 0, -1)]
        seg += [at(0, 300), at(130, 0), at(0, -300), at(0, -15000)]
        self.assertTrue(all(ref.edge_circle_gap(a, b, circle) > ref.KEEP_MARGIN_M for a, b in zip(seg, seg[1:])))
        for level in range(4):
            line = ref.simplify(seg, level)
            for a, b in zip(line, line[1:]):
                self.assertGreater(ref.edge_circle_gap(a, b, circle), 0, f"level {level}")

    def test_both_ends_of_an_antimeridian_crossing_stay(self):
        """Round 2 review: taken the short way, fixes either side of the antimeridian are
        collinear; the two beside the crossing must stay, as tiles never draw the crossing edge."""
        seg = [{"lat": 0.0, "lon": lon, "keep": False} for lon in (179.998, 179.9995, -179.9995, -179.998)]
        for level in range(4):
            self.assertEqual([p["lon"] for p in ref.simplify(seg, level)], [179.998, 179.9995, -179.9995, -179.998])

    def test_a_continuous_straight_route_keeps_chords_the_tiles_draw(self):
        """Issue #124: 20 km north sampled every 50 m, then a 10 km jump: no chord over
        MAX_CHORD_M except the jump itself."""
        def at(y):
            lat, lon = ref.unproject(50.0, 10.0, 0, y)
            return {"lat": lat, "lon": lon, "keep": False}

        seg = [at(i * 50.0) for i in range(401)] + [at(30000.0 + i * 50.0) for i in range(21)]
        for level in range(4):
            line = ref.simplify(seg, level)
            long = [ref.haversine_m(a, b) for a, b in zip(line, line[1:]) if ref.haversine_m(a, b) > ref.MAX_CHORD_M]
            self.assertEqual(len(long), 1, f"level {level}")
            self.assertAlmostEqual(long[0], 10000.0, delta=1.0)


class AntimeridianTests(unittest.TestCase):
    """Longitude differences run the short way round, as the phone's zone geometry takes them."""

    def test_a_circle_over_the_antimeridian_holds_both_sides(self):
        circle = {"lat": 0.0, "lon": 179.9999, "radius_m": 100.0}
        self.assertLess(ref.point_circle_gap({"lat": 0.0, "lon": -179.9999}, circle), 0)
        gap = ref.edge_circle_gap({"lat": 0.0005, "lon": 179.999}, {"lat": 0.0005, "lon": -179.999}, circle)
        self.assertAlmostEqual(gap, 55.6 - 100.0, delta=1.0)
        self.assertEqual(ref.unwrapped(540.0, 0.0), -180.0)
        far = ref.edge_circle_gap({"lat": 0.0, "lon": 179.9995}, {"lat": 0.0, "lon": -179.9995},
                                  {"lat": 0.0, "lon": 0.0, "radius_m": 1000.0})
        self.assertGreater(far, 19_000_000)

    def test_simplification_runs_the_short_way(self):
        """Straight stretches either side of the crossing simplify; the crossing's ends stay."""
        lons = (179.997, 179.998, 179.999, -179.999, -179.998, -179.997)
        seg = [{"lat": 0.0, "lon": lon, "keep": False} for lon in lons]
        self.assertEqual([p["lon"] for p in ref.simplify(seg, 0)], [179.997, 179.999, -179.999, -179.997])


class ZoneFilterFixtureTests(unittest.TestCase):
    """The test-only zone filter fixture is held to its schema as strictly as a body."""

    def errors(self, instance):
        return Validator(os.path.join(ROOT, "docs", "api", "schemas")).errors(instance, "zone-filter.schema.json")

    def test_the_negative_fixture_lacks_only_one_stored_break(self):
        bad = load("geometry", "invalid", "zone-filter--missing-break.json")
        self.assertEqual(self.errors(bad), ["$.cases[0].stored[2]: missing 'break_before'"])

    def test_every_stored_field_is_required_and_typed(self):
        for field in ("ms", "east_m", "synthetic", "break_before", "keep"):
            for change in ("missing", "mistyped"):
                with self.subTest(field=field, change=change):
                    data = load("geometry", "valid", "zone-filter--cases.json")
                    if change == "missing":
                        del data["cases"][0]["stored"][0][field]
                    else:
                        data["cases"][0]["stored"][0][field] = "false"
                    self.assertEqual(len(self.errors(data)), 1)

    def test_unknown_fields_and_values_out_of_range_fail(self):
        for where, key, value in (
            ((), "extra", 0),
            (("centre",), "lat", 91),
            (("point",), "course", 360),
            (("cases", 0), "radii_m", []),
            (("cases", 0), "lines", -1),
            (("cases", 0, "raw", 0), "keep", True),
            (("cases", 0, "stored", 0), "ms", -1),
        ):
            with self.subTest(where=where, key=key):
                data = load("geometry", "valid", "zone-filter--cases.json")
                node = data
                for step in where:
                    node = node[step]
                node[key] = value
                self.assertEqual(len(self.errors(data)), 1)


class WatchFixtureTests(unittest.TestCase):
    def acked(self, committed):
        n = 0
        while n + 1 in committed:
            n += 1
        return n

    def test_out_of_order_and_repeated_batches(self):
        order = [
            ("watch-batch--out-of-order-1-of-2-seq2.json", "watch-phone-context--after-seq2-only.json"),
            ("watch-batch--out-of-order-2-of-2-seq1.json", "watch-phone-context--after-seq1.json"),
            ("watch-batch--repeated-1-of-2-seq3.json", "watch-phone-context--after-repeated-seq3.json"),
            ("watch-batch--repeated-2-of-2-seq3.json", "watch-phone-context--after-repeated-seq3.json"),
        ]
        committed = set()
        for batch_name, context_name in order:
            batch = load("watch", "valid", batch_name)
            committed.add(batch["seq"])
            context = load("watch", "valid", context_name)
            self.assertEqual(context["ack"]["install_id"], batch["install_id"])
            self.assertEqual(context["ack"]["acked_seq"], self.acked(committed), batch_name)
        self.assertEqual(load("watch", "valid", order[2][0]), load("watch", "valid", order[3][0]))

    def test_watch_floor_never_above_last_seq(self):
        for name in sorted(os.listdir(os.path.join(FIX, "watch", "valid"))):
            if name.startswith("watch-context--"):
                context = load("watch", "valid", name)
                if context["schema"] == 2:
                    self.assertLessEqual(context["acked_seq"], context["last_seq"], name)

    def test_schema_one_has_no_floor_and_schema_two_requires_it(self):
        v = Validator(os.path.join(ROOT, "docs", "api", "schemas"))
        legacy = load("watch", "valid", "watch-context--schema1-legacy.json")
        self.assertFalse(v.errors(dict(legacy, acked_seq=0), "watch-context.schema.json") == [])
        floor = load("watch", "valid", "watch-context--schema2-floor.json")
        self.assertEqual(v.errors(floor, "watch-context.schema.json"), [])
        self.assertTrue(v.errors({k: x for k, x in floor.items() if k != "acked_seq"}, "watch-context.schema.json"))

    def test_reset_flow_closes_the_gap_in_one_round_trip(self):
        """DEC-056: the phone store was reset (ack null) while the watch had acked through 3 and holds 4."""
        reset = load("watch", "valid", "watch-phone-context--after-reset.json")
        self.assertIsNone(reset["ack"])
        floor = load("watch", "valid", "watch-context--floor-3.json")
        batch = load("watch", "valid", "watch-batch--seq4-after-floor.json")
        after = load("watch", "valid", "watch-phone-context--after-floor.json")
        self.assertEqual(batch["install_id"], floor["install_id"])
        self.assertEqual(batch["seq"], floor["acked_seq"] + 1)
        self.assertLessEqual(batch["seq"], floor["last_seq"])
        committed = set(range(1, floor["acked_seq"] + 1)) | {batch["seq"]}
        self.assertEqual(after["ack"], {"install_id": floor["install_id"], "acked_seq": self.acked(committed)})

    def test_sequence_bound(self):
        self.assertEqual(load("watch", "invalid", "watch-batch--seq-overflow.json")["seq"], ref.MAX_WATCH_SEQ + 1)
        ctx = load("watch", "invalid", "watch-context--seq-overflow.json")
        self.assertEqual(ctx["acked_seq"], ref.MAX_WATCH_SEQ + 1)

    def test_batch_size_boundaries(self):
        self.assertEqual(len(load("overland", "valid", "overland-batch--max-1000-features.json")["locations"]), 1000)
        self.assertEqual(len(load("overland", "invalid", "overland-batch--1001-features.json")["locations"]), 1001)
        self.assertEqual(len(load("watch", "invalid", "watch-batch--501-points.json")["points"]), 501)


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

    def test_the_plausible_speed_is_the_same_on_every_side(self):
        import re

        for path, pattern in (
            (("Sources", "TrackexCore", "Model", "DisplayedPoints.swift"), r"static let maxPlausibleSpeed: Double = ([0-9.]+)"),
            (("hub", "src", "geo", "segments.rs"), r"pub const MAX_PLAUSIBLE_SPEED_MPS: f64 = ([0-9.]+);"),
        ):
            with open(os.path.join(ROOT, *path), encoding="utf-8") as f:
                found = re.search(pattern, f.read())
            self.assertIsNotNone(found, path)
            self.assertEqual(float(found.group(1)), ref.MAX_PLAUSIBLE_SPEED_MPS, path)

    def test_import_device_id_matches_reference(self):
        import re

        self.assertEqual(self.values["importDeviceID"], json.dumps(ref.IMPORT_DEVICE_ID))
        with open(os.path.join(ROOT, "hub", "src", "store", "points.rs"), encoding="utf-8") as f:
            rust = re.search(r'pub const IMPORT_DEVICE_ID: &str = "([^"]*)";', f.read())
        self.assertIsNotNone(rust)
        self.assertEqual(rust.group(1), ref.IMPORT_DEVICE_ID)

    def test_watch_sequence_cap_matches_reference_and_leaves_headroom(self):
        import re

        cap = re.fullmatch(
            r"Int\(clamping:\s*min\(Int64\(([0-9_]+)\),\s*Int64\(Int\.max\)\s*-\s*1\)\)",
            self.values["maxWatchSeq"],
        )
        self.assertIsNotNone(cap, "Swift must cap the sequence below the platform Int limit")
        self.assertEqual(int(cap.group(1).replace("_", "")), ref.MAX_WATCH_SEQ)


class ImportIdentityTests(unittest.TestCase):
    """Interface 2 (DEC-054): imports are keyed under one install-independent device_id."""

    def test_upload_device_id_per_source(self):
        for source in ref.SOURCE_PRIORITY:
            expected = "import" if source in ("health", "gpx", "timeline") else "install-1"
            self.assertEqual(ref.upload_device_id(source, "install-1"), expected, source)

    def test_watch_points_go_out_under_their_watch_install(self):
        # DEC-059: the phone install for phone points, the batch's watch install for watch points.
        self.assertEqual(ref.upload_device_id("watch", "install-1", "watch-1"), "watch-1")
        self.assertEqual(ref.upload_device_id("watch", "install-1"), "install-1")
        self.assertEqual(ref.upload_device_id("phone", "install-1", "watch-1"), "install-1")
        self.assertEqual(ref.upload_device_id("health", "install-1", "watch-1"), "import")
        batch = load("overland", "valid", "overland-batch--watch-health-and-file-sources.json")
        # The import points keep a phone id here on purpose: the hub keys them under `import` whatever they carry.
        watch = [f["properties"] for f in batch["locations"] if f["properties"]["trackex_source"] == "watch"]
        self.assertTrue(watch)
        for p in watch:
            self.assertEqual(p["device_id"], ref.upload_device_id("watch", "fixture-phone", "fixture-watch"))

    def test_import_sources_fixture_is_all_import(self):
        batch = load("overland", "valid", "overland-batch--import-sources.json")
        sources = {f["properties"]["trackex_source"] for f in batch["locations"]}
        self.assertEqual(sources, set(ref.IMPORT_SOURCES))
        for f in batch["locations"]:
            p = f["properties"]
            self.assertEqual(p["device_id"], ref.upload_device_id(p["trackex_source"], "any-install"))



class DeleteKeysTests(unittest.TestCase):
    """Interface 5 delete-keys (DEC-058): an import undo removes exactly the named import keys."""

    @staticmethod
    def stored(batch):
        """The batch as the hub stores it: interface 1 points with their device_id."""
        points = []
        for f in batch["locations"]:
            p = f["properties"]
            local = datetime.fromisoformat(p["timestamp"])
            points.append({
                "timestamp": ref.format_utc(local),
                "utc_offset_min": int(local.utcoffset().total_seconds() // 60),
                "lat": f["geometry"]["coordinates"][1], "lon": f["geometry"]["coordinates"][0],
                "source": p["trackex_source"], "device_id": ref.upload_device_id(p["trackex_source"], "x"),
                "break_before": bool(p.get("trackex_break", False)),
                "import_run": p.get("trackex_import_run"),
            })
        return points

    def test_gpx_undo_removes_only_named_gpx_keys(self):
        batch = load("overland", "valid", "overland-batch--import-sources.json")
        undo = load("hub", "valid", "delete-keys--gpx-import.json")
        remaining, deleted, kept, keys = ref.delete_keys(
            self.stored(batch), undo["source"], undo["run"], undo["timestamps"])
        self.assertEqual((deleted, kept), (2, 0))
        self.assertEqual(len(keys), 3)  # the third key is not stored but is still tombstoned
        self.assertEqual([p["source"] for p in remaining].count("gpx"), 1)
        self.assertEqual([p["source"] for p in remaining].count("health"), 3)
        self.assertEqual([p["source"] for p in remaining].count("timeline"), 2)
        breaks = [(p["source"], p["timestamp"]) for p in remaining if p["break_before"]]
        self.assertEqual(breaks, [("gpx", "2026-06-16T08:00:40Z")])

    def test_segments_break_across_a_deleted_key_only(self):
        """DEC-060: a tombstone splits the pair of same-source points around it, in any arrival order."""
        def pt(second):
            return {"timestamp": f"2026-06-14T07:00:{second:02d}Z", "utc_offset_min": 0, "lat": 0.0, "lon": 0.0,
                    "source": "gpx", "device_id": ref.IMPORT_DEVICE_ID, "event": None, "break_before": False}
        points = [pt(s) for s in (0, 10, 20, 30, 40)]
        tombstone = (ref.IMPORT_DEVICE_ID, ref.epoch_ms(pt(25)), "gpx")
        other = (ref.IMPORT_DEVICE_ID, ref.epoch_ms(pt(5)), "health")
        for order in (points, points[::-1]):
            segs = ref.segments(order, [tombstone, other])
            self.assertEqual([[p["timestamp"][-3:-1] for p in seg] for seg in segs], [["00", "10", "20"], ["30", "40"]])
        self.assertEqual(len(ref.segments(points)), 1)

    def test_rows_of_another_run_or_no_run_are_kept(self):
        batch = load("overland", "valid", "overland-batch--import-sources.json")
        undo = load("hub", "valid", "delete-keys--gpx-import.json")
        for other in ("another-run", None):
            points = self.stored(batch)
            for p in points:
                if p["source"] == "gpx":
                    p["import_run"] = other
            remaining, deleted, kept, keys = ref.delete_keys(
                points, undo["source"], undo["run"], undo["timestamps"])
            self.assertEqual((deleted, kept), (0, 2))
            self.assertEqual([p["source"] for p in remaining].count("gpx"), 3)
            self.assertEqual(len(keys), 1)  # only the key with no stored row is tombstoned
            self.assertFalse([p for p in remaining if p["break_before"]])

    def test_request_names_no_coordinates(self):
        schema = strict_load(os.path.join(ROOT, "docs", "api", "schemas", "delete-keys.schema.json"))
        self.assertEqual(set(schema["properties"]), {"source", "run", "timestamps"})
        self.assertEqual(set(schema["required"]), {"source", "run", "timestamps"})
        self.assertEqual(set(schema["properties"]["source"]["enum"]), set(ref.IMPORT_SOURCES))
        self.assertFalse(schema["additionalProperties"])

    def test_reply_has_exactly_deleted_and_kept(self):
        schema = strict_load(os.path.join(ROOT, "docs", "api", "schemas", "delete-keys-reply.schema.json"))
        self.assertEqual(set(schema["properties"]), {"deleted", "kept"})
        self.assertEqual(set(schema["required"]), {"deleted", "kept"})
        self.assertFalse(schema["additionalProperties"])

    def test_tracking_sources_are_refused(self):
        with self.assertRaises(ValueError):
            ref.delete_keys([], "phone", "R1", ["2026-06-16T08:00:00Z"])

    def test_bad_run_is_refused(self):
        with self.assertRaises(ValueError):
            ref.delete_keys([], "gpx", "not a token", ["2026-06-16T08:00:00Z"])


if __name__ == "__main__":
    unittest.main()
