"""Tests for the TrackexE2E commands' input and result checks, against synthetic local stand-ins only.

Needs the built program in TRACKEX_E2E_BIN (tools/e2e/tests/run.sh sets it). No hub and no network.
"""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

BINARY = os.environ.get("TRACKEX_E2E_BIN", "")
DAY = "2026-06-01"
ZONE = {"lat": 10.0, "lon": -30.0, "radius_m": 100}


@unittest.skipUnless(BINARY, "TRACKEX_E2E_BIN is not set")
class CommandTestCase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)

    def run_tool(self, *args):
        # No hub settings and no fault reach the program, so a valid day-check stops before any request.
        env = {k: v for k, v in os.environ.items() if not k.startswith(("TRACKEX_HUB_", "TRACKEX_E2E_"))}
        done = subprocess.run([BINARY, *args], capture_output=True, text=True, env=env, cwd=self.tmp,
                              timeout=60, check=False)
        return done.returncode, done.stdout, done.stderr

    def write(self, name, value):
        path = self.tmp / name
        path.write_text(value if isinstance(value, str) else json.dumps(value))
        return str(path)


class OptionTests(CommandTestCase):
    def usage_error(self, *args):
        code, _, err = self.run_tool(*args)
        self.assertEqual(code, 2, (args, err))
        self.assertIn("usage:", err, args)

    def test_missing_empty_repeated_reversed_and_unknown_arguments_are_usage_errors(self):
        zones = self.write("zones.json", [ZONE])
        upload = ["upload", "--hub", "h", "--work", "w"]
        seed = ["seed-day", "--hub", "h", "--config", "c", "--work", "w"]
        check = ["day-check", DAY, "--zones", zones]
        for command, first in ((upload, 1), (seed, 1), (check, 2)):
            for at in range(first, len(command), 2):
                name, value = command[at], command[at + 1]
                before, after = command[:at], command[at + 2:]
                self.usage_error(*before, *after)  # missing option
                self.usage_error(*before, name, *after)  # missing value
                self.usage_error(*before, name, "", *after)  # empty
                self.usage_error(*command, name, value)  # repeated
                self.usage_error(*before, value, name, *after)  # value before its name
            self.usage_error(*command, "--bogus", "x")
            self.usage_error(*command, "extra")
        self.usage_error(*upload, "--deletions", "--deletions")
        self.usage_error(*seed, "--deletions")
        self.usage_error("day-check", "--zones", zones, DAY)
        self.usage_error("unknown")
        self.usage_error()

    def test_valid_commands_pass_the_argument_checks_in_any_order(self):
        missing = str(self.tmp / "no-such-hub")
        work = str(self.tmp / "work")
        for args in (["upload", "--hub", missing, "--work", work],
                     ["upload", "--deletions", "--work", work + "2", "--hub", missing],
                     ["seed-day", "--work", work, "--config", "c", "--hub", missing]):
            code, _, err = self.run_tool(*args)
            self.assertEqual(code, 1, (args, err))
            self.assertIn("FAIL:", err)


class ZoneFileTests(CommandTestCase):
    def check(self, text):
        code, _, err = self.run_tool("day-check", DAY, "--zones", self.write("zones.json", text))
        self.assertEqual(code, 2, (text, err))
        return err

    def test_ambiguous_or_incomplete_definitions_are_refused(self):
        good = '"lat":10,"lon":-30,"radius_m":100'
        bad = [f'[{{{good},"lat":11}}]', f'[{{{good},"radius_m":100}}]', f'[{{{good},"l\\u0061t":11}}]',
               f'{{"zones":[{{{good}}}],"zones":[{{{good}}}]}}', f'{{"zones":[{{{good},"lon":1}}]}}',
               "[]", '{"zones":[]}', "{}", "[1]"]
        for key in ZONE:
            for value in (True, False, "10", None):
                bad.append(json.dumps([{**ZONE, key: value}]))
            bad.append(json.dumps([{k: v for k, v in ZONE.items() if k != key}]))
        bad += [json.dumps([{**ZONE, "radius_m": r}]) for r in (9.999, 5000.001)]
        for text in bad:
            # Reaching the hub settings check would mean the file had been accepted.
            self.assertNotIn("TRACKEX_HUB_URL", self.check(text), text)

    def test_another_encoding_cannot_hide_a_repeated_member(self):
        path = self.tmp / "zones.json"
        path.write_bytes('[{"lat":10,"lat":11,"lon":-30,"radius_m":100}]'.encode("utf-16-le"))
        code, _, err = self.run_tool("day-check", DAY, "--zones", str(path))
        self.assertEqual(code, 2, err)
        self.assertIn("UTF-8", err)

    def test_both_shapes_and_the_boundary_radii_are_read(self):
        two = [{**ZONE, "radius_m": 10}, {**ZONE, "radius_m": 5000}]
        for value in ([ZONE], {"zones": [ZONE]}, two, {"zones": two}):
            self.assertIn("TRACKEX_HUB_URL", self.check(json.dumps(value)), value)


class ChildOutputTests(CommandTestCase):
    """seed-day runs `<hub> ... invite`; the stand-in writes 1 MiB to each pipe, standard error first."""

    def stand_in(self, status):
        script = self.tmp / "stand-in-hub.sh"
        script.write_text("#!/bin/sh\n"
                          "head -c 1048576 /dev/zero | tr '\\0' e >&2\n"
                          "echo END-OF-DIAGNOSTICS >&2\n"
                          "printf '{'; head -c 1048576 /dev/zero | tr '\\0' ' '; printf '}'\n"
                          f"exit {status}\n")
        script.chmod(0o755)
        return self.run_tool("seed-day", "--hub", str(script), "--config", "c", "--work", str(self.tmp / "w"))

    def test_a_failing_child_keeps_its_status_and_diagnostics(self):
        code, _, err = self.stand_in(3)
        self.assertEqual(code, 1)
        self.assertIn("stand-in-hub.sh exited 3", err)
        self.assertIn("END-OF-DIAGNOSTICS", err)

    def test_a_succeeding_child_finishes_and_its_output_is_read(self):
        code, _, err = self.stand_in(0)
        self.assertEqual(code, 1)
        self.assertIn("unexpected invite output", err)


class DaySummaryTests(CommandTestCase):
    def replay(self, *pages):
        value = [[{"date": date, "point_count": count} for date, count in page] for page in pages]
        return self.run_tool("replay-days", "--pages", self.write("pages.json", value))

    def test_a_repeated_date_fails_whatever_its_count(self):
        right, wrong = (DAY, 3), (DAY, 4)
        for pages in ([[right, right]], [[wrong, right]], [[right], [right]], [[wrong], [], [right]]):
            code, out, err = self.replay(*pages)
            self.assertEqual(code, 1, (pages, out, err))
            self.assertIn(f"repeats day {DAY}", err)

    def test_empty_pages_missing_days_and_continuation_pass(self):
        code, out, err = self.replay([], [(DAY, 3)], [], [("2026-06-04", 5)])
        self.assertEqual(code, 0, err)
        self.assertEqual(out, f"{DAY} 3\n2026-06-04 5\n")
        code, out, err = self.replay([])
        self.assertEqual((code, out), (0, ""), err)


class AntimeridianTests(CommandTestCase):
    def verdict(self, centre_lon, radius, points, lines):
        zones = self.write("zones.json", [{"lat": 0, "lon": centre_lon, "radius_m": radius}])
        geometry = self.write("geometry.json", {"points": points, "lines": lines})
        return self.run_tool("replay-verdict", "--zones", zones, "--input", geometry)

    def test_a_point_across_the_antimeridian_is_inside(self):
        for centre, other in ((179.9995, -179.9995), (-179.9995, 179.9995)):
            code, _, err = self.verdict(centre, 200, [[0, other]], [])
            self.assertEqual(code, 1, err)
            self.assertIn("1 point(s) lie inside zone 1", err)

    def test_a_line_across_the_antimeridian_enters(self):
        ends = [[0, 179.99], [0, -179.99]]
        for centre in (180, -180):
            for line in (ends, ends[::-1]):
                code, _, err = self.verdict(centre, 100, ends, [line])
                self.assertEqual(code, 1, (centre, line, err))
                self.assertIn("line(s) at level 0 enter zone 1", err)

    def test_the_short_way_round_does_not_cross_the_far_side(self):
        ends = [[0, 179.99], [0, -179.99]]
        code, out, err = self.verdict(0, 5000, ends, [ends])
        self.assertEqual(code, 0, err)
        self.assertIn("stay outside 1 zone(s)", out)


if __name__ == "__main__":
    unittest.main()
