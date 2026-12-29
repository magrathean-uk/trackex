"""Tests for tools/e2e/day_check_db.py against a fixture database (synthetic coordinates only)."""

import json
import math
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOOL = HERE.parent / "day_check_db.py"
SCRIPT = HERE.parent / "day-check.sh"
PILOT = HERE.parents[1] / "pilot"
DAY = "2026-06-14"
CENTRE = (50.0, 10.0)
M = math.degrees(1 / 6371008.8)


def north(m):
    return CENTRE[0] + m * M, CENTRE[1]


def feature(coords, described=None):
    lines = [{"source": "watch", "mean_speed_mps": 1.5} for _ in coords] if described is None else described
    return json.dumps({"type": "Feature", "geometry": {"type": "MultiLineString", "coordinates": coords},
                       "properties": {"date": DAY, "lines": lines}})


class DayCheckDbTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.db = os.path.join(self.tmp.name, "hub.sqlite")
        self.zones = os.path.join(self.tmp.name, "zones.json")
        self.zone(100)

    def zone(self, radius):
        Path(self.zones).write_text(json.dumps([{"lat": CENTRE[0], "lon": CENTRE[1], "radius_m": radius}]))

    def seed(self, point_offsets=(500,), levels=None, day=DAY, db=None):
        """levels: {level: (vertex_count, geojson text)}."""
        conn = sqlite3.connect(db or self.db)
        conn.execute("CREATE TABLE points (id INTEGER PRIMARY KEY, day TEXT, lat REAL, lon REAL)")
        conn.execute("CREATE TABLE day_geometry (day TEXT, level INTEGER, geojson TEXT, vertex_count INTEGER)")
        for m in point_offsets:
            conn.execute("INSERT INTO points (day, lat, lon) VALUES (?, ?, ?)", (day, *north(m)))
        for level, (count, text) in (levels or {}).items():
            conn.execute("INSERT INTO day_geometry VALUES (?, ?, ?, ?)", (day, level, text, count))
        conn.commit()
        conn.close()

    def lines_at(self, **by_level):
        """levels for the given {"l0": [line, ...]} entries, a vertex count from the lines."""
        return {int(k[1:]): (sum(len(x) for x in v), feature(v)) for k, v in by_level.items()}

    def all_levels(self, *lines):
        return self.lines_at(**{f"l{lv}": list(lines) for lv in range(4)})

    def run_tool(self, *args, env=None, script=False):
        environ = {**os.environ, "TRACKEX_HUB_DB": self.db, **(env or {})}
        command = ["bash", str(SCRIPT), *args] if script else [sys.executable, "-I", str(TOOL), *args]
        p = subprocess.run(command, capture_output=True, text=True, env=environ)
        return p.returncode, p.stdout + p.stderr

    def line(self, *offsets):
        return [[CENTRE[1], north(m)[0]] for m in offsets]

    def test_clean_day_passes_and_names_counts_only(self):
        self.seed(levels=self.all_levels(self.line(500, 600)))
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 0, out)
        self.assertIn("1 points and 4 lines at levels 0-3 stay outside 1 zone(s)", out)
        self.assertNotIn("50.", out)

    def test_day_without_points_fails(self):
        self.seed(day="2026-06-01")
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 1)
        self.assertIn("has no points", out)

    def test_point_inside_zone_fails(self):
        self.seed(point_offsets=(500, 10), levels=self.all_levels(self.line(500, 600)))
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 1)
        self.assertIn("1 point(s) lie inside zone 1", out)

    def test_line_entering_zone_fails_at_its_level(self):
        levels = self.all_levels(self.line(500, 600))
        levels.update(self.lines_at(l2=[self.line(-300, 300)]))
        self.seed(levels=levels)
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 1)
        self.assertIn("1 line(s) at level 2 enter zone 1", out)
        self.assertNotIn("lie inside", out)

    def test_crossing_with_an_empty_cache_cannot_be_judged(self):
        # two consecutive fixes 300 m either side of the zone and no cached geometry: not a pass
        self.seed(point_offsets=(-300, 300))
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 3, out)
        self.assertIn("level 0 not cached; run with TRACKEX_DAYCHECK_ROUTE=api to build it", out)

    def test_one_uncached_level_cannot_be_judged(self):
        levels = self.all_levels(self.line(500, 600))
        del levels[3]
        self.seed(levels=levels)
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 3, out)
        self.assertIn("level 3 not cached", out)
        self.assertNotIn("level 2 not cached", out)

    def test_a_real_failure_wins_over_an_uncached_level(self):
        self.seed(point_offsets=(500, 10))
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 1)
        self.assertIn("lie inside zone 1", out)

    def test_blank_cached_levels_are_cached_empty_levels(self):
        # a day with one outside point caches an empty string and vertex_count 0 at all four levels
        self.seed(levels={lv: (0, "") for lv in range(4)})
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 0, out)
        self.assertIn("1 points and 0 lines", out)

    def test_blank_rows_survive_the_ssh_route(self):
        self.seed(levels={lv: (0, "") for lv in range(4)})
        bindir = os.path.join(self.tmp.name, "bin")
        os.mkdir(bindir)
        Path(bindir, "sudo").write_text('#!/bin/sh\nshift\nexec "$@"\n')
        os.chmod(Path(bindir, "sudo"), 0o755)
        stub = os.path.join(self.tmp.name, "ssh-stub")
        Path(stub).write_text(f'#!/bin/sh\nshift 2\nPATH={bindir}:$PATH exec sh -c "$1"\n')
        os.chmod(stub, 0o755)
        env = {"TRACKEX_HUB_DB": "", "TRACKEX_HUB_SSH": stub, "TRACKEX_HUB_DB_PATH": self.db}
        code, out = self.run_tool(DAY, "--zones", self.zones, env=env)
        self.assertEqual(code, 0, out)
        self.assertIn("1 points and 0 lines", out)

    def test_zero_vertex_count_rows_are_skipped_as_the_hub_skips_them(self):
        levels = self.all_levels(self.line(500, 600))
        levels[1] = (0, feature([self.line(-300, 300)]))
        self.seed(levels=levels)
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 0, out)

    def test_cache_the_hub_would_rebuild_cannot_be_judged(self):
        levels = self.all_levels(self.line(500, 600))
        levels[0] = (2, feature([self.line(500, 600)], described=[]))  # properties.lines shorter than coordinates
        levels[1] = (2, "not json")
        levels[2] = (2, json.dumps({"type": "Feature", "geometry": {"type": "MultiLineString",
                                                                   "coordinates": [self.line(500, 600)]}}))
        self.seed(levels=levels)
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 3, out)
        for level in (0, 1, 2):
            self.assertIn(f"level {level} cache is unreadable or stale", out)
        self.assertNotIn("Traceback", out)

    def test_line_metadata_the_hub_would_reject_cannot_be_judged(self):
        # The hub's reader refuses the same cases: cached_text_with_wrong_types_is_not_read in hub/src/geo/day.rs.
        line = self.line(500, 600)
        good = {"source": "watch", "mean_speed_mps": 1.5}
        cases = {
            "no source": ([line], [{"mean_speed_mps": 1.5}]),
            "null source": ([line], [{**good, "source": None}]),
            "text speed": ([line], [{**good, "mean_speed_mps": "1.5"}]),
            "box of three": ([line], [{**good, "bbox": [10.0, 50.0, 10.1]}]),
            "text in the box": ([line], [{**good, "bbox": [10.0, 50.0, 10.1, "50.1"]}]),
            "description not an object": ([line], ["watch"]),
            "three ordinates": ([[[*p, 0.0] for p in line]], [good]),
            "one ordinate": ([[[p[0]] for p in line]], [good]),
            "true ordinate": ([[line[0], [True, 50.1]]], [good]),
            "text ordinates": ([[[str(x) for x in p] for p in line]], [good]),
            "ordinate that is not finite": ([[line[0], [float("inf"), 50.1]]], [good]),
            "ordinate too large for a float": ([[line[0], [10**400, 50.1]]], [good]),
            "line not a list": ([{}], [good]),
        }
        for name, (coords, described) in cases.items():
            with self.subTest(name):
                levels = self.all_levels(line)
                levels[2] = (2, feature(coords, described=described))
                path = os.path.join(self.tmp.name, f"{name}.sqlite")
                self.seed(levels=levels, db=path)
                code, out = self.run_tool(DAY, "--zones", self.zones, env={"TRACKEX_HUB_DB": path})
                self.assertEqual(code, 3, out)
                self.assertIn("level 2 cache is unreadable or stale", out)
                for level in (0, 1, 3):
                    self.assertNotIn(f"level {level} ", out)
                self.assertNotIn("Traceback", out)
                self.assertNotIn("50.", out)

    def test_optional_line_metadata_may_be_absent_or_null(self):
        line = self.line(500, 600)
        levels = self.all_levels(line)
        levels[0] = (2, feature([line], described=[{"source": "watch"}]))
        levels[1] = (2, feature([line], described=[{"source": "watch", "mean_speed_mps": None, "bbox": None}]))
        levels[2] = (2, feature([line], described=[{"source": "phone", "mean_speed_mps": 2,
                                                    "bbox": [10, 50.004, 10.0, 50.006]}]))
        self.seed(levels=levels)
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 0, out)
        self.assertIn("4 lines", out)

    def test_a_real_failure_wins_over_line_metadata_the_hub_would_reject(self):
        levels = self.all_levels(self.line(500, 600))
        levels[0] = (2, feature([self.line(500, 600)], described=[{"mean_speed_mps": 1.5}]))
        levels.update(self.lines_at(l3=[self.line(-300, 300)]))
        self.seed(levels=levels)
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 1, out)
        self.assertIn("1 line(s) at level 3 enter zone 1", out)

    def test_zone_radius_outside_the_contract_range_is_usage(self):
        self.seed(levels=self.all_levels(self.line(500, 600)))
        for radius in (5, 9.9, 5001):
            self.zone(radius)
            self.assertEqual(self.run_tool(DAY, "--zones", self.zones)[0], 2, radius)
        for radius in (10, 5000):  # accepted (5000 m reaches the point 500 m away, so that run fails as a check, not usage)
            self.zone(radius)
            self.assertIn(self.run_tool(DAY, "--zones", self.zones)[0], (0, 1), radius)

    def test_an_ambiguous_or_non_numeric_zones_file_exits_2(self):
        # The day is clean for the zone as plainly written, so a lenient reading would exit 0 or 1, not 2.
        self.seed(levels=self.all_levels(self.line(500, 600)))
        good = '"lat": 50.0, "lon": 10.0, "radius_m": 100'
        entries = {
            "repeated lat": good + ', "lat": 0.0',
            "repeated radius, same value": good + ', "radius_m": 100',
            "repeated after unescaping": good + r', "l\u0061t": 0.0',
            "repeated unused member": good + ', "name": "a", "name": "b"',
        }
        for key, value in (("lat", "50.0"), ("lon", "10.0"), ("radius_m", "100")):
            for name, bad in (("text", f'"{value}"'), ("true", "true"), ("false", "false"), ("null", "null"),
                              ("list", f"[{value}]"), ("NaN", "NaN"), ("Infinity", "Infinity"),
                              ("overflow", "1e400"), ("huge integer", "1" + "0" * 400)):
                entries[f"{name} {key}"] = good.replace(f'"{key}": {value}', f'"{key}": {bad}')
            entries[f"missing {key}"] = good.replace(f'"{key}"', '"other"')
        texts = {name: "[{%s}]" % entry for name, entry in entries.items()}
        texts["repeated wrapper"] = '{"zones": [{%s}], "zones": [{%s}]}' % (good, good)
        texts["entry not an object"] = "[[50.0, 10.0, 100]]"
        texts["nested too deeply"] = "[" * 100000
        for name, text in texts.items():
            with self.subTest(name):
                Path(self.zones).write_text(text)
                code, out = self.run_tool(DAY, "--zones", self.zones)
                self.assertEqual(code, 2, out)
                self.assertIn("zone", out)
                self.assertNotIn("Traceback", out)
                self.assertNotIn("50.", out)

    def test_both_zone_shapes_and_range_limits_are_read(self):
        self.seed(levels=self.all_levels(self.line(500, 600)))
        zone = {"lat": 50, "lon": 10.0, "radius_m": 10, "name": "synthetic"}
        far = [{"lat": lat, "lon": lon, "radius_m": 5000} for lat in (-90, 90) for lon in (-180, 180)]
        for data in ([zone], {"zones": [zone]}, {"zones": [zone, *far], "version": 1}):
            with self.subTest(data=data):
                Path(self.zones).write_text(json.dumps(data))
                code, out = self.run_tool(DAY, "--zones", self.zones)
                self.assertEqual(code, 0, out)

    def test_ambiguous_or_inconsistent_cached_geometry_cannot_be_judged(self):
        clean, crossing = self.line(500, 600), self.line(-300, 300)
        text = feature([clean])
        twice = '"coordinates": ' + json.dumps([clean])
        cases = {
            # the second, clean value is the one a lenient decoder keeps
            "repeated coordinates": (2, text.replace(twice, f'"coordinates": {json.dumps([crossing])}, {twice}')),
            "repeated source": (2, text.replace('"source": "watch"', '"source": "watch", "source": "watch"')),
            "NaN in an unused member": (2, text.replace('"date"', '"extra": NaN, "date"')),
            "longitude out of range": (2, feature([[[190.0, p[1]] for p in clean]])),
            "latitude out of range": (2, feature([[[p[0], 91.0] for p in clean]])),
            "empty line": (2, feature([clean, []])),
            "no lines but vertices counted": (2, feature([])),
            "empty text but vertices counted": (2, ""),
            "fewer vertices than counted": (99, text),
            "nested too deeply": (2, "[" * 100000),
        }
        for name, row in cases.items():
            with self.subTest(name):
                levels = self.all_levels(clean)
                levels[2] = row
                path = os.path.join(self.tmp.name, f"{name}.sqlite")
                self.seed(levels=levels, db=path)
                code, out = self.run_tool(DAY, "--zones", self.zones, env={"TRACKEX_HUB_DB": path})
                self.assertEqual(code, 3, out)
                self.assertIn("level 2 cache is unreadable or stale", out)
                self.assertNotIn("Traceback", out)
                self.assertNotIn("50.", out)

    def antimeridian_day(self, points, line, zone_lon=179.9999):
        """A day on the equator near the antimeridian; `points` and `line` are longitudes."""
        Path(self.zones).write_text(json.dumps([{"lat": 0.0, "lon": zone_lon, "radius_m": 100}]))
        levels = {lv: (len(line), feature([[[lon, 0.0] for lon in line]])) for lv in range(4)} if line else {}
        self.seed(point_offsets=(), levels=levels)
        conn = sqlite3.connect(self.db)
        conn.executemany("INSERT INTO points (day, lat, lon) VALUES (?, 0.0, ?)", [(DAY, lon) for lon in points])
        conn.commit()
        conn.close()
        code, out = self.run_tool(DAY, "--zones", self.zones)
        os.remove(self.db)
        return code, out

    def test_a_zone_over_the_antimeridian_holds_the_far_side(self):
        code, out = self.antimeridian_day([-179.9999], [-179.99, -179.98])
        self.assertEqual(code, 1, out)
        self.assertIn("1 point(s) lie inside zone 1", out)

    def test_a_line_across_the_antimeridian_enters_in_either_order(self):
        for line in ([179.998, -179.998], [-179.998, 179.998]):
            with self.subTest(line=line):
                code, out = self.antimeridian_day(line, line)
                self.assertEqual(code, 1, out)
                self.assertIn("1 line(s) at level 0 enter zone 1", out)
                self.assertNotIn("lie inside", out)

    def test_a_crossing_line_does_not_enter_a_distant_zone(self):
        for line in ([179.998, -179.998], [-179.998, 179.998]):
            with self.subTest(line=line):
                code, out = self.antimeridian_day(line, line, zone_lon=0.0)
                self.assertEqual(code, 0, out)

    def test_the_rim_tolerance_holds_across_the_antimeridian(self):
        # A line of one vertex just inside the rim: within 0.1 m it stays outside, 1 m in it enters.
        for depth, want in ((0.05, 0), (1.0, 1)):
            with self.subTest(depth=depth):
                lon = 179.9999 + (100 - depth) * M - 360
                code, out = self.antimeridian_day([-179.99], [lon])
                self.assertEqual(code, want, out)

    def test_an_uncached_crossing_cannot_be_judged(self):
        code, out = self.antimeridian_day([179.998, -179.998], [])
        self.assertEqual(code, 3, out)

    def test_bad_input_exits_2(self):
        self.seed()
        self.assertEqual(self.run_tool(DAY)[0], 2)
        self.assertEqual(self.run_tool("2026-6-1", "--zones", self.zones)[0], 2)
        self.assertEqual(self.run_tool("2026-02-30", "--zones", self.zones)[0], 2)
        code, out = self.run_tool(DAY, "--zones", self.db)
        self.assertEqual((code, "zones file" in out), (2, True))

    def test_a_zones_file_without_a_zone_exits_2(self):
        # The day is clean, so only the empty list can stop the run: it must not pass having compared nothing.
        self.seed(levels=self.all_levels(self.line(500, 600)))
        for text in ("[]", '{"zones": []}'):
            with self.subTest(text=text):
                Path(self.zones).write_text(text)
                code, out = self.run_tool(DAY, "--zones", self.zones)
                self.assertEqual(code, 2, out)
                self.assertIn("holds no zone", out)

    def test_unreadable_database_exits_2(self):
        code, out = self.run_tool(DAY, "--zones", self.zones)  # no database created
        self.assertEqual(code, 2)
        self.assertNotIn("Traceback", out)

    def test_copy_with_a_fragment_character_in_its_name_is_the_one_read(self):
        path = os.path.join(self.tmp.name, "copy#2.sqlite")
        self.seed(levels=self.all_levels(self.line(500, 600)), db=path)
        code, out = self.run_tool(DAY, "--zones", self.zones, env={"TRACKEX_HUB_DB": path})
        self.assertEqual(code, 0, out)
        self.assertEqual(sorted(os.listdir(self.tmp.name)).count("copy"), 0)

    def test_wrapper_accepts_only_db_and_api_routes(self):
        self.seed(levels=self.all_levels(self.line(500, 600)))
        code, out = self.run_tool(DAY, "--zones", self.zones, env={"TRACKEX_DAYCHECK_ROUTE": "sqlite"}, script=True)
        self.assertEqual(code, 2)
        self.assertIn("must be db or api", out)
        code, out = self.run_tool(DAY, "--zones", self.zones, env={"TRACKEX_DAYCHECK_ROUTE": "db"}, script=True)
        self.assertEqual(code, 0, out)

    def test_a_run_leaves_no_bytecode_cache(self):
        self.seed(levels=self.all_levels(self.line(500, 600)))
        self.run_tool(DAY, "--zones", self.zones, script=True)
        self.assertFalse((PILOT / "__pycache__").exists())


if __name__ == "__main__":
    unittest.main()
