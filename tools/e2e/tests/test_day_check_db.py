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
DAY = "2026-06-14"
CENTRE = (50.0, 10.0)
M = math.degrees(1 / 6371008.8)


def north(m):
    return CENTRE[0] + m * M, CENTRE[1]


class DayCheckDbTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.db = os.path.join(self.tmp.name, "hub.sqlite")
        self.zones = os.path.join(self.tmp.name, "zones.json")
        Path(self.zones).write_text(json.dumps([{"lat": CENTRE[0], "lon": CENTRE[1], "radius_m": 100}]))

    def seed(self, point_offsets=(500,), lines=None, day=DAY):
        conn = sqlite3.connect(self.db)
        conn.execute("CREATE TABLE points (id INTEGER PRIMARY KEY, day TEXT, lat REAL, lon REAL)")
        conn.execute("CREATE TABLE day_geometry (day TEXT, level INTEGER, geojson TEXT, vertex_count INTEGER)")
        for m in point_offsets:
            conn.execute("INSERT INTO points (day, lat, lon) VALUES (?, ?, ?)", (day, *north(m)))
        for level, coords in (lines or {}).items():
            feature = {"type": "Feature", "geometry": {"type": "MultiLineString", "coordinates": coords}}
            conn.execute("INSERT INTO day_geometry VALUES (?, ?, ?, 0)", (day, level, json.dumps(feature)))
        conn.commit()
        conn.close()

    def run_tool(self, *args, zones=None):
        env = dict(os.environ, TRACKEX_HUB_DB=self.db)
        p = subprocess.run([sys.executable, "-I", str(TOOL), *args], capture_output=True, text=True, env=env)
        return p.returncode, p.stdout + p.stderr

    def line(self, *offsets):
        return [[CENTRE[1], north(m)[0]] for m in offsets]

    def test_clean_day_passes_and_names_counts_only(self):
        self.seed(lines={lv: [self.line(500, 600)] for lv in range(4)})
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
        self.seed(point_offsets=(500, 10))
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 1)
        self.assertIn("1 point(s) lie inside zone 1", out)

    def test_line_entering_zone_fails_at_its_level(self):
        self.seed(lines={2: [self.line(-300, 300)]})
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 1)
        self.assertIn("1 line(s) at level 2 enter zone 1", out)
        self.assertNotIn("lie inside", out)

    def test_uncached_level_is_noted_not_failed(self):
        self.seed(lines={0: [self.line(500, 600)]})
        code, out = self.run_tool(DAY, "--zones", self.zones)
        self.assertEqual(code, 0, out)
        self.assertIn("level 3 not cached", out)

    def test_bad_input_exits_2(self):
        self.seed()
        self.assertEqual(self.run_tool(DAY)[0], 2)
        self.assertEqual(self.run_tool("2026-6-1", "--zones", self.zones)[0], 2)
        code, out = self.run_tool(DAY, "--zones", self.db)
        self.assertEqual((code, "zones file" in out), (2, True))

    def test_unreadable_database_exits_2(self):
        code, out = self.run_tool(DAY, "--zones", self.zones)  # no database created
        self.assertEqual(code, 2)
        self.assertNotIn("Traceback", out)


if __name__ == "__main__":
    unittest.main()
