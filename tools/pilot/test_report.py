"""Tests for tools/pilot/report.py with synthetic logs and a stub hub serving fixtures/history/."""

import contextlib
import copy
import datetime as dt
import io
import json
import math
import os
import random
import shutil
import sqlite3
import stat
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest import mock

import importlib.util
import sys

# Loaded by path, so the tests also run under `python3 -I` (no script directory on sys.path).
_spec = importlib.util.spec_from_file_location("report", Path(__file__).resolve().with_name("report.py"))
report = importlib.util.module_from_spec(_spec)
sys.modules["report"] = report
_spec.loader.exec_module(report)

REPO = Path(__file__).resolve().parents[2]
DAY_FIXTURE = REPO / "fixtures" / "history" / "valid" / "day-detail--zone-day.json"
PHONE = (50.0, 10.0)
T0 = 1781420400.0  # 2026-06-14T07:00:00Z, the fixture day
TOKEN = "stub-tool-token"
TOKEN_REF = "op://test/hub-tool/token"


def iso(t):
    return dt.datetime.fromtimestamp(t, dt.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def north(origin, metres):
    return origin[0] + math.degrees(metres / report.EARTH_RADIUS_M), origin[1]


class Log:
    """Synthetic diagnostics lines in the interface 9 shape."""

    def __init__(self):
        self.lines = []

    def add(self, t, device, kind, **fields):
        self.lines.append({"t": iso(t), "device": device, "build": "7", "commit": "abc1234",
                           "kind": kind, "fields": fields})

    def fix(self, t, position, speed=5.0, kept=True, full_accuracy=True, source="gps"):
        self.add(t, "watch", "fix", ts=round(t * 1000), lat=position[0], lon=position[1], speed=speed,
                 accuracy=5.0, kept=kept, full_accuracy=full_accuracy, source=source)

    def summary(self, t, *, gps=0, phone=0, full_in_zone=0, window_s=60.0, demand="full"):
        self.add(t, "watch", "session", event="fix_summary", fixes=gps + phone, kept=0, full_accuracy=gps + phone,
                 gps=gps, phone=phone, full_in_zone=full_in_zone, demand=demand, window_s=window_s,
                 accuracy_median=8.0, accuracy_best=5.0)

    def deliver(self, t, times, committed=True, app_state="not_running"):
        self.add(t, "phone", "transfer", direction="received", committed=committed, app_state=app_state,
                 install_id="0f6c2b1e-8d4a-4c55-9a0e-5b2f6e7d8c90", seq=1, count=len(times),
                 timestamps=",".join(str(round(x * 1000)) for x in times))

    def outing(self, name, start, times, *, mechanism="A", touches=None, first_m=100.0, spacing_m=100.0,
               speeds=None, deliver=True, zone=None, zone_centre=True):
        start_fields = {"outing": name, "mechanism": mechanism, "phone_lat": PHONE[0], "phone_lon": PHONE[1]}
        if zone and zone_centre:
            start_fields.update(zone_lat=PHONE[0], zone_lon=PHONE[1], zone_radius_m=zone)
        elif zone:
            # What builds from #213 on write: the radius alone, no coordinate of the place or the zone.
            start_fields = {"outing": name, "mechanism": mechanism, "zone_radius_m": zone}
        self.add(start, "watch", "session", event="outing_start", **start_fields)
        if touches is not False:
            default = 0 if mechanism == "A" else 1
            self.add(start + 0.5, "watch", "session", event="tracking_start",
                     trigger="auto" if mechanism == "A" else "action_button",
                     touches=default if touches is None else touches)
        for i, t in enumerate(times):
            self.fix(t, north(PHONE, first_m + i * spacing_m), speed=(speeds or {}).get(i, 5.0))
        self.add(times[-1] + 1 if times else start + 1, "watch", "session", event="outing_end", outing=name)
        if deliver:
            self.deliver(times[-1] + 2 if times else start + 2, times)

    def write(self, directory, name="watch.jsonl"):
        path = Path(directory) / name
        with open(path, "a", encoding="utf-8") as handle:
            for line in self.lines:
                handle.write(json.dumps(line) + "\n")
        return path


def run(argv):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        code = report.main(argv)
    return code, out.getvalue() + err.getvalue()


def phase_sections(out):
    """The summary's output by phase number, each section ending where the next begins."""
    return {section.split()[1]: section for section in out.split("\n\n")[1:]}


def exported(lines):
    """The lines as the app's export writes them: location fields gone, keys sorted, whole doubles without a point."""
    location = {"lat", "lon", "phone_lat", "phone_lon", "zone_lat", "zone_lon", "zone_radius_m", "zone_edge_m",
                "radius_m", "distance_m"}

    def plain(value):
        return int(value) if isinstance(value, float) and value.is_integer() else value

    return [json.dumps(dict(line, fields={k: plain(v) for k, v in line["fields"].items() if k not in location}),
                       sort_keys=True, separators=(",", ":")) for line in lines]


def write_lines(path, lines):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join((line if isinstance(line, str) else json.dumps(line)) + "\n" for line in lines),
                    encoding="utf-8")


class LogDirTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name

    def tearDown(self):
        self.tmp.cleanup()

    def check(self, log, command="outing", extra=()):
        log.write(self.dir)
        return run([command, "--logs", self.dir, *extra])


class CandidateTests(LogDirTest):
    def test_coordinate_free_candidate_receipt(self):
        log = Log()
        log.fix(1, (44.123456, -71.654321))
        log.deliver(2, [1])
        log.add(3, "phone", "alert", watchdog="notification_presented", reason="private detail")
        log.add(4, "phone", "import", feature="health-import", workouts=3, stored=48, seconds=2.5)
        log.add(5, "phone", "wake", feature="health-import", reason="protected-data-available")
        code, output = self.check(log, "candidate", [
            "--mode", "synthetic", "--outstanding-batches", "1", "--alert", "shown", "--map", "updated",
            "--health-progress", "counted", "--foreground-response", "responsive",
        ])
        self.assertEqual(code, 0, output)
        receipt = json.loads(output)
        self.assertEqual((receipt["build"], receipt["commit"], receipt["receipt"]), ("7", "abc1234", "recorded"))
        self.assertEqual(receipt["event_order"], ["Watch batch committed", "Foreground alert presented",
                         "Health routes imported", "Health retried after protected data became available"])
        self.assertEqual(receipt["health_runs"], [{"routes": 3, "stored": 48, "seconds": 2.5}])
        self.assertEqual(receipt["observed"]["outstanding_batches"], 1)
        self.assertNotIn("44.123456", output)
        self.assertNotIn("private detail", output)
        self.assertNotIn("0f6c2b1e", output)

    def test_missing_observation_is_explicit(self):
        log = Log()
        log.add(1, "phone", "launch")
        code, output = self.check(log, "candidate", ["--mode", "field"])
        self.assertEqual(code, 1, output)
        receipt = json.loads(output)
        self.assertEqual(receipt["receipt"], "incomplete")
        self.assertIn("watch", receipt["missing"])
        self.assertIsNone(receipt["observed"]["alert"])

    def health_receipt(self, *runs):
        """The receipt of a log that is complete apart from its Health runs, each given as its import line's fields."""
        with tempfile.TemporaryDirectory() as directory:
            log = Log()
            log.fix(0.5, PHONE)
            log.deliver(1, [1])
            for i, fields in enumerate(runs):
                log.add(2 + i, "phone", "import", feature="health-import", **fields)
            log.write(directory)
            code, output = run(["candidate", "--logs", directory, "--mode", "synthetic", "--outstanding-batches", "0",
                                "--alert", "shown", "--map", "updated", "--health-progress", "counted",
                                "--foreground-response", "responsive"])
        return code, json.loads(output)

    def test_a_health_total_that_was_not_measured_leaves_the_receipt_incomplete(self):
        good = {"workouts": 3, "stored": 48, "seconds": 2.5}
        for field, shown in (("workouts", "routes"), ("stored", "stored")):
            for value in ("absent", None, -1, 0.5, 3.0, True, False, "3"):
                with self.subTest(field=field, value=value):
                    fields = {k: v for k, v in good.items() if k != field}
                    if value != "absent":
                        fields[field] = value
                    code, receipt = self.health_receipt(fields)
                    self.assertEqual((code, receipt["receipt"]), (1, "incomplete"))
                    self.assertEqual(receipt["missing"], ["health import totals"])
                    self.assertEqual(receipt["health_runs"], [{"routes": 3, "stored": 48, "seconds": 2.5, shown: None}])

    def test_a_recorded_zero_is_a_measured_health_total(self):
        code, receipt = self.health_receipt({"workouts": 1, "stored": 0, "seconds": 0})
        self.assertEqual((code, receipt["receipt"], receipt["missing"]), (0, "recorded", []))
        self.assertEqual(receipt["health_runs"], [{"routes": 1, "stored": 0, "seconds": 0}])

    def test_one_incomplete_health_run_among_several_leaves_the_receipt_incomplete(self):
        runs = [{"workouts": 3, "stored": 48, "seconds": 2.5}, {"workouts": 2, "seconds": 1.5, "reason": "private detail"},
                {"workouts": 1, "stored": 7, "seconds": 0.5}]
        code, receipt = self.health_receipt(*runs)
        self.assertEqual((code, receipt["receipt"], receipt["missing"]), (1, "incomplete", ["health import totals"]))
        self.assertEqual(receipt["health_runs"], [{"routes": 3, "stored": 48, "seconds": 2.5},
                                                  {"routes": 2, "stored": None, "seconds": 1.5},
                                                  {"routes": 1, "stored": 7, "seconds": 0.5}])
        self.assertNotIn("private detail", json.dumps(receipt))
        code, receipt = self.health_receipt(runs[0], runs[2])
        self.assertEqual((code, receipt["receipt"]), (0, "recorded"))


class OutingTests(LogDirTest):
    def walk(self, count=6, step=20):
        return [T0 + 10 + i * step for i in range(count)]

    def test_passing_outing_under_a(self):
        log = Log()
        log.outing("o1", T0, self.walk(), first_m=299)
        code, out = self.check(log)
        self.assertEqual(code, 0, out)
        self.assertIn("PASS outing o1", out)

    def test_since_ignores_an_older_failing_outing(self):
        log = Log()
        log.outing("old", T0, self.walk(), first_m=301)
        log.outing("new", T0 + 1000, [T0 + 1010 + i * 20 for i in range(6)], first_m=100)
        code, out = self.check(log)
        self.assertEqual(code, 1, out)
        code, out = run(["outing", "--logs", self.dir, "--since", iso(T0 + 900)])
        self.assertEqual(code, 0, out)
        self.assertIn("1 of 1 outings pass", out)

    def test_first_point_301_m_away_fails(self):
        log = Log()
        log.outing("o1", T0, self.walk(), first_m=301)
        code, out = self.check(log)
        self.assertEqual(code, 1)
        self.assertIn("FAIL outing o1: first point: 301.0 m", out)

    def test_first_point_measured_to_the_zone_edge(self):
        log = Log()
        log.outing("inside", T0, self.walk(), first_m=499, zone=200)
        log.outing("far", T0 + 1000, [T0 + 1010 + i * 20 for i in range(4)], first_m=501, zone=200)
        code, out = self.check(log)
        self.assertEqual(code, 1)
        self.assertIn("PASS outing inside", out)
        self.assertIn("FAIL outing far: first point: 301.0 m", out)

    def test_a_zone_start_measures_the_first_point_from_its_fix_line(self):
        log = Log()
        log.outing("near", T0, self.walk(), first_m=900, zone=200, zone_centre=False)
        log.outing("far", T0 + 1000, [T0 + 1010 + i * 20 for i in range(4)], first_m=900, zone=200, zone_centre=False)
        first_fixes = [line for line in log.lines if line["kind"] == "fix"]
        first_fixes[0]["fields"]["zone_edge_m"] = 250.0
        first_fixes[len(self.walk())]["fields"]["zone_edge_m"] = 301.0
        code, out = self.check(log)
        self.assertIn("PASS outing near", out)
        self.assertIn("FAIL outing far: first point: 301.0 m", out)

    def test_a_zone_start_without_coordinates_is_not_failed_on_the_first_point(self):
        log = Log()
        log.outing("inside", T0, self.walk(), first_m=900, zone=200, zone_centre=False)
        code, out = self.check(log)
        self.assertEqual(code, 0, out)
        self.assertIn("PASS outing inside", out)

    def test_moving_gap_of_60_s_passes_and_61_s_fails(self):
        log = Log()
        log.outing("ok", T0, [T0 + 10, T0 + 70, T0 + 90])
        log.outing("gap", T0 + 1000, [T0 + 1010, T0 + 1071, T0 + 1090])
        code, out = self.check(log)
        self.assertEqual(code, 1)
        self.assertIn("PASS outing ok", out)
        self.assertIn("FAIL outing gap: moving gap: 61 s", out)

    def test_gap_while_not_moving_passes(self):
        log = Log()
        log.outing("still", T0, [T0 + 10, T0 + 300, T0 + 320], speeds={0: 0.5})
        code, out = self.check(log)
        self.assertEqual(code, 0, out)

    def home_start(self, log, name, start, *, verdict="near", answer_after_end=0.1, to_full=False, distance=4.0,
                   ages=(5.0, 5.0), proven=None):
        """Build 11 at home: a ping times out, the watch goes to zone sleep, a heartbeat ends the outing and the
        late answer to the ping arrives just after."""
        log.add(start - 32, "watch", "session", event="presence_ping", id=f"ping-{name}", queued=True, route="transfer")
        log.add(start - 0.001, "watch", "session", event="state", **{"from": "dormant", "to": "zone-sleep"},
                reason="presence_timeout", mechanism="A")
        log.add(start, "watch", "session", event="outing_start", outing=name, mechanism="A", zone_radius_m=150.0)
        log.add(start + 0.001, "watch", "session", event="tracking_start", outing=name, mechanism="A", touches=0,
                trigger="auto")
        if to_full:
            log.add(start + 100, "watch", "session", event="state", **{"from": "zone-sleep", "to": "full"},
                    reason="zone_exit", mechanism="A")
        end = start + 3000
        log.add(end, "watch", "session", event="state", **{"from": "zone-sleep", "to": "dormant"},
                reason="heartbeat", mechanism="A")
        log.add(end, "watch", "session", event="outing_end", outing=name)
        proof = {} if distance is None else {"distance_m": distance}
        if proven is not None:
            proof["proximity_proven"] = proven
        for key, age in zip(("phone_fix_age_s", "watch_fix_age_s"), ages):
            if age is not None:
                proof[key] = age
        log.add(end + answer_after_end, "watch", "session", event="presence_answer", id=f"ping-{name}",
                verdict=verdict, matched=False, **proof)

    def test_false_start_at_home_is_not_judged(self):
        log = Log()
        self.home_start(log, "home", T0)
        log.outing("walk", T0 + 5000, [T0 + 5010 + i * 20 for i in range(6)])
        code, out = self.check(log)
        self.assertEqual(code, 0, out)
        self.assertIn("FALSE START outing home: the phone answered near 4.0 m away", out)
        self.assertIn("1 of 1 outings pass; 1 false start(s) not judged", out)

    def test_a_false_start_proven_without_a_distance_is_not_judged(self):
        # What builds from round 3 on write: whether the fixes were within the near radius, not the distance.
        log = Log()
        self.home_start(log, "home", T0, distance=None, proven=True)
        self.home_start(log, "unproven", T0 + 10000, distance=None, proven=False)
        log.outing("walk", T0 + 20000, [T0 + 20010 + i * 20 for i in range(6)])
        code, out = self.check(log)
        self.assertIn("FALSE START outing home: the phone answered near within 150 m", out)
        self.assertNotIn("FALSE START outing unproven", out)

    def test_only_false_starts_leave_nothing_to_judge(self):
        log = Log()
        self.home_start(log, "home", T0)
        code, out = self.check(log)
        self.assertEqual(code, 1, out)
        self.assertIn("FAIL no phone-less outing in the logs (1 false start(s))", out)

    def test_outing_at_home_without_a_near_answer_still_fails(self):
        # "fixless": a near verdict without fixes (the fallback) proves no proximity; "distant": over 150 m apart;
        # "stale": both fixes 75 s old at the answer (review of round 2), the distance describes earlier positions;
        # "future": a negative age (review of round 3) is no fresh fix.
        for name, kwargs in (("far", {"verdict": "far"}), ("late", {"answer_after_end": 61}),
                             ("tracked", {"to_full": True}), ("fixless", {"distance": None}),
                             ("distant", {"distance": 151.0}), ("stale", {"distance": 8.0, "ages": (75.0, 75.0)}),
                             ("stale-phone", {"ages": (61.0, 5.0)}), ("stale-watch", {"ages": (5.0, 61.0)}),
                             ("ageless", {"ages": (None, None)}), ("future", {"distance": 8.0, "ages": (-75.0, 10.0)}),
                             ("future-watch", {"ages": (5.0, -1.0)})):
            with self.subTest(name):
                shutil.rmtree(self.dir)
                os.mkdir(self.dir)
                log = Log()
                self.home_start(log, name, T0, **kwargs)
                code, out = self.check(log)
                self.assertEqual(code, 1, out)
                self.assertIn(f"FAIL outing {name}: kept points: no kept watch point", out)
                self.assertNotIn("FALSE START", out)

    def test_lost_watch_point_fails(self):
        log = Log()
        times = self.walk()
        log.outing("o1", T0, times, deliver=False)
        log.deliver(times[-1] + 2, times[:2] + times[3:])
        code, out = self.check(log)
        self.assertEqual(code, 1)
        self.assertIn("FAIL outing o1: exactly once: 1 kept point(s) never reached the phone", out)

    def test_duplicated_watch_point_fails(self):
        log = Log()
        times = self.walk()
        log.outing("o1", T0, times)
        log.deliver(times[-1] + 5, times[1:2])
        code, out = self.check(log)
        self.assertEqual(code, 1)
        self.assertIn("FAIL outing o1: exactly once: 1 kept point(s) reached the phone twice", out)

    def test_repeated_uncommitted_batch_is_not_a_duplicate(self):
        log = Log()
        times = self.walk()
        log.outing("o1", T0, times)
        log.deliver(times[-1] + 5, times, committed=False)
        code, out = self.check(log)
        self.assertEqual(code, 0, out)

    def test_touch_count_per_mechanism(self):
        log = Log()
        log.outing("a-touched", T0, self.walk(), touches=1)
        log.outing("b-one", T0 + 1000, [T0 + 1010 + i * 20 for i in range(3)], mechanism="B", first_m=900)
        log.outing("b-none", T0 + 2000, [T0 + 2010 + i * 20 for i in range(3)], mechanism="B", touches=0)
        code, out = self.check(log)
        self.assertEqual(code, 1)
        self.assertIn("FAIL outing a-touched: touch count: 1 touches, mechanism A needs 0", out)
        self.assertIn("PASS outing b-one", out)
        self.assertIn("FAIL outing b-none: touch count: 0 touches, mechanism B needs 1", out)

    def test_absent_values_fail(self):
        log = Log()
        log.outing("no-start", T0, self.walk(), touches=False)
        log.add(T0 + 1000, "watch", "session", event="outing_start", outing="no-points", mechanism="A",
                phone_lat=PHONE[0], phone_lon=PHONE[1])
        log.add(T0 + 1001, "watch", "session", event="tracking_start", trigger="auto", touches=0)
        log.add(T0 + 1100, "watch", "session", event="outing_end", outing="no-points")
        log.add(T0 + 2000, "watch", "session", event="outing_start", outing="no-phone", mechanism="A")
        log.add(T0 + 2001, "watch", "session", event="tracking_start", trigger="auto", touches=0)
        log.fix(T0 + 2010, PHONE)
        log.deliver(T0 + 2020, [T0 + 2010])
        code, out = self.check(log)
        self.assertEqual(code, 1)
        self.assertIn("FAIL outing no-start: touch count: no tracking_start", out)
        self.assertIn("FAIL outing no-points: kept points: no kept watch point", out)
        self.assertNotIn("FAIL outing no-phone: first point", out)
        self.assertIn("FAIL outing no-phone: outing end: no outing_end line", out)

    def test_outing_start_without_an_id_fails(self):
        log = Log()
        log.outing("", T0, self.walk())
        log.outing("o2", T0 + 1000, [T0 + 1010 + i * 20 for i in range(3)])
        code, out = self.check(log)
        self.assertEqual(code, 1)
        self.assertIn("FAIL outing watch.jsonl:1: outing id: outing_start has no outing id", out)
        self.assertIn("FAIL outing watch.jsonl:1: outing end: no outing_end line", out)
        self.assertIn("PASS outing o2", out)

    def test_repeated_outing_id_pairs_each_start_with_its_own_end(self):
        log = Log()
        log.outing("walk", T0, self.walk())
        log.outing("walk", T0 + 1000, [T0 + 1010, T0 + 1071, T0 + 1090])
        code, out = self.check(log)
        self.assertEqual(code, 1)
        self.assertIn("PASS outing walk: 0 touches, 6 kept points", out)
        self.assertIn("FAIL outing walk: moving gap: 61 s", out)
        self.assertNotIn("outing end", out)

    def test_malformed_transfer_timestamps_are_unusable_input(self):
        log = Log()
        log.outing("o1", T0, self.walk(), deliver=False)
        log.add(T0 + 200, "phone", "transfer", direction="received", committed=True, app_state="background",
                timestamps="12,abc")
        code, out = self.check(log)
        self.assertEqual(code, 2)
        self.assertIn("timestamps holds 'abc', not epoch ms", out)

    def test_logs_without_an_outing_fail(self):
        log = Log()
        log.add(T0, "watch", "heartbeat", stale=False)
        code, out = self.check(log)
        self.assertEqual(code, 1)
        self.assertIn("FAIL no phone-less outing", out)

    def test_malformed_line_is_unusable_input(self):
        Path(self.dir, "bad.jsonl").write_text('{"t":"x"}\n', encoding="utf-8")
        code, out = run(["outing", "--logs", self.dir])
        self.assertEqual(code, 2)
        self.assertIn("bad.jsonl:1: not a diagnostics line", out)

    def test_empty_logs_are_unusable_input(self):
        Path(self.dir, "empty.jsonl").write_text("\n", encoding="utf-8")
        code, out = run(["summary", self.dir])
        self.assertEqual(code, 2)
        self.assertIn("no diagnostics line", out)

    def test_watch_log_received_by_the_phone_counts_once(self):
        # A phone container pull brings the watch log the phone received (Library/Application Support/Pilot/
        # watch-logs/<uuid>-trackex-diagnostics-watch-...jsonl); a direct watch pull of the same lines may sit beside it.
        log = Log()
        log.outing("o1", T0, [T0 + 10 + i * 20 for i in range(6)], first_m=100)
        log.write(self.dir)
        received = Path(self.dir, "phone", "Pilot", "watch-logs")
        received.mkdir(parents=True)
        log.write(received, "0b6f-trackex-diagnostics-watch-11-abc1234.jsonl")
        code, out = run(["outing", "--logs", self.dir])
        self.assertEqual(code, 0, out)
        self.assertIn("PASS outing o1", out)

    def test_reads_the_line_swift_writes(self):
        line = ('{"t":"2026-06-14T07:00:00.250Z","device":"watch","build":"42","commit":"abc1234",'
                '"kind":"fix","fields":{"kept":true,"lat":50.5,"speed":null,"ts":1781420400250}}\n')
        Path(self.dir, "swift.jsonl").write_text(line, encoding="utf-8")
        events = report.load_events([self.dir])
        self.assertEqual(events[0].t, T0 + 0.25)
        self.assertEqual(report.kept_points(events)[0].f("ts"), 1781420400250)


class StubHub:
    """Serves GET /v1/days/{date} from fixtures/history/ plus the given watch points, 20 per page."""

    def __init__(self, watch_times, raw=None):
        fixture = json.loads(DAY_FIXTURE.read_text(encoding="utf-8"))
        points = list(fixture["points"])
        for t in watch_times:
            point = copy.deepcopy(fixture["points"][0])
            point.update(timestamp=iso(t), source="watch")
            points.append(point)
        self.day, self.points, self.requests, self.raw = fixture["date"], points, [], raw
        hub = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                hub.requests.append(self.path)
                if self.headers.get("Authorization") != f"Bearer {TOKEN}":
                    return self.reply(401, {"error": {"code": "unauthorized", "message": "bearer"}})
                if hub.raw is not None:
                    return self.reply(200, hub.raw)
                path, _, query = self.path.partition("?")
                date = path.rsplit("/", 1)[-1]
                page = int(query.split("=")[1][1:]) if query.startswith("cursor=") else 0
                points = hub.points if date == hub.day else []
                chunk = points[page * 20:(page + 1) * 20]
                more = (page + 1) * 20 < len(points)
                self.reply(200, {"date": date, "points": chunk, "cursor": f"p{page + 1}" if more else None})

            def reply(self, status, body):
                data = body if isinstance(body, bytes) else json.dumps(body).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


class HubOutingTests(LogDirTest):
    def setUp(self):
        super().setUp()
        op = Path(self.dir).parent / f"op-cached-{os.getpid()}-{id(self)}"
        op.write_text(f"#!/bin/sh\n[ \"$1\" = \"{TOKEN_REF}\" ] && echo {TOKEN}\n", encoding="utf-8")
        op.chmod(op.stat().st_mode | stat.S_IXUSR)
        self.op = op
        self.env = mock.patch.dict(os.environ, {"TRACKEX_OP_CACHED": str(op)})
        self.env.start()
        self.times = [T0 + 10 + i * 20 for i in range(5)]

    def tearDown(self):
        self.env.stop()
        self.op.unlink()
        super().tearDown()

    def hub_check(self, hub_times, raw=None):
        hub = StubHub(hub_times, raw)
        self.addCleanup(hub.close)
        log = Log()
        log.outing("o1", T0, self.times, deliver=False)
        log.write(self.dir)
        code, out = run(["outing", "--logs", self.dir, "--hub-api", "--hub-url", hub.url, "--token-ref", TOKEN_REF])
        return code, out, hub

    def test_every_watch_point_on_the_hub_once_passes(self):
        code, out, hub = self.hub_check(self.times)
        self.assertEqual(code, 0, out)
        self.assertIn("PASS outing o1", out)
        self.assertTrue(any("cursor=p2" in r for r in hub.requests), hub.requests)
        self.assertTrue(all(r.startswith("/v1/days/") for r in hub.requests))

    def test_lost_watch_point_on_the_hub_fails(self):
        code, out, _ = self.hub_check(self.times[:-1])
        self.assertEqual(code, 1)
        self.assertIn("FAIL outing o1: exactly once: 1 kept point(s) never reached the hub", out)

    def test_duplicated_watch_point_on_the_hub_fails(self):
        code, out, _ = self.hub_check(self.times + self.times[:1])
        self.assertEqual(code, 1)
        self.assertIn("FAIL outing o1: exactly once: 1 kept point(s) reached the hub twice", out)

    def test_malformed_hub_page_is_unusable_input(self):
        for raw in (b"not json", {"points": [{"source": "watch"}]}, {"cursor": None}):
            with self.subTest(raw=raw):
                code, out, _ = self.hub_check(self.times, raw)
                self.assertEqual(code, 2, out)
                self.assertIn("returned an unreadable page", out)
                self.assertNotIn("Traceback", out)

    def test_wrong_bearer_is_unusable_input(self):
        self.op.write_text("#!/bin/sh\necho wrong\n", encoding="utf-8")
        code, out, _ = self.hub_check(self.times)
        self.assertEqual(code, 2)
        self.assertIn("replied 401", out)
        self.assertNotIn("wrong", out)

    def test_missing_token_is_unusable_input(self):
        self.op.write_text("#!/bin/sh\nexit 1\n", encoding="utf-8")
        code, out, _ = self.hub_check(self.times)
        self.assertEqual(code, 2)
        self.assertIn("hub token", out)

    def test_the_token_reference_has_no_default(self):
        log = Log()
        log.outing("o1", T0, self.times, deliver=False)
        log.write(self.dir)
        with mock.patch.dict(os.environ):
            os.environ.pop("TRACKEX_HUB_TOKEN_REF", None)
            code, out = run(["outing", "--logs", self.dir, "--hub-api", "--hub-url", "https://10.0.0.1:8443"])
        self.assertEqual(code, 2)
        self.assertIn("--token-ref", out)

    def test_https_hub_needs_a_pinned_fingerprint(self):
        Log().write(self.dir)
        log = Log()
        log.outing("o1", T0, self.times)
        log.write(self.dir)
        code, out = run(["outing", "--logs", self.dir, "--hub-api", "--hub-url", "https://10.0.0.1:8443",
                         "--token-ref", TOKEN_REF])
        self.assertEqual(code, 2)
        self.assertIn("needs --fingerprint", out)


class HubDbOutingTests(LogDirTest):
    """Delivery read from the hub database: a local copy (mode=ro, immutable) and the ssh route through a stand-in ssh."""

    def setUp(self):
        super().setUp()
        self.times = [T0 + 10 + i * 20 for i in range(5)]
        self.dbdir = tempfile.mkdtemp()
        self.addCleanup(lambda: shutil.rmtree(self.dbdir, ignore_errors=True))
        self.db = os.path.join(self.dbdir, "hub.sqlite")

    def seed(self, watch_times, extra=(), day=None, phone_times=(), deleted=(), db=None, wal=False):
        day = day or iso(T0)[:10]
        conn = sqlite3.connect(db or self.db)
        if wal:
            conn.execute("PRAGMA journal_mode=WAL")
        conn.execute("CREATE TABLE points (id INTEGER PRIMARY KEY, ts_ms INTEGER, source TEXT, day TEXT, lat REAL, lon REAL)")
        conn.execute("CREATE TABLE deleted_keys (device_id TEXT, ts_ms INTEGER, source TEXT)")
        for t in list(watch_times) + list(extra):
            conn.execute("INSERT INTO points (ts_ms, source, day, lat, lon) VALUES (?, 'watch', ?, 50, 10)",
                         (round(t * 1000), day))
        for t in phone_times:
            conn.execute("INSERT INTO points (ts_ms, source, day, lat, lon) VALUES (?, 'phone', ?, 50, 10)",
                         (round(t * 1000), day))
        conn.execute("INSERT INTO points (ts_ms, source, day, lat, lon) VALUES (1, 'phone', ?, 50, 10)", (day,))
        for t in deleted:
            conn.execute("INSERT INTO deleted_keys VALUES ('dev', ?, 'watch')", (round(t * 1000),))
        conn.commit()
        conn.close()
        log = Log()
        log.outing("o1", T0, self.times)
        log.write(self.dir)

    def run_db(self, extra_args=("--hub",), env=None):
        with mock.patch.dict(os.environ, env or {}):
            return run(["outing", "--logs", self.dir, *extra_args])

    def test_every_watch_point_in_the_database_once_passes(self):
        self.seed(self.times)
        code, out = self.run_db(["--hub", "--hub-db", self.db])
        self.assertEqual(code, 0, out)
        self.assertIn("1 of 1 outings pass", out)

    def test_lost_and_duplicated_points_fail(self):
        self.seed(self.times[:-1])
        code, out = self.run_db(["--hub", "--hub-db", self.db])
        self.assertEqual(code, 1)
        self.assertIn("1 kept point(s) never reached the hub", out)
        os.unlink(self.db)
        self.seed(self.times, extra=self.times[:1])
        code, out = self.run_db(["--hub", "--hub-db", self.db])
        self.assertEqual(code, 1)
        self.assertIn("1 kept point(s) reached the hub twice", out)

    def test_hub_db_alone_gives_the_verdict_of_hub(self):
        # five committed phone deliveries in the logs, four rows in the copy: --hub-db must not fall back to the phone
        self.seed(self.times[:-1])
        for args in (["--hub-db", self.db], ["--hub", "--hub-db", self.db]):
            code, out = self.run_db(args)
            self.assertEqual(code, 1, out)
            self.assertIn("1 kept point(s) never reached the hub", out)

    def test_hub_db_and_hub_api_exclude_each_other(self):
        self.seed(self.times)
        code, out = self.run_db(["--hub-db", self.db, "--hub-api"])
        self.assertEqual(code, 2)
        self.assertIn("exclude each other", out)

    def test_phone_row_at_a_watch_timestamp_is_not_a_delivery(self):
        self.seed(self.times[:-1], phone_times=self.times[-1:])
        code, out = self.run_db(["--hub", "--hub-db", self.db])
        self.assertEqual(code, 1, out)
        self.assertIn("1 kept point(s) never reached the hub", out)

    def test_points_stored_under_the_neighbouring_local_day_count(self):
        for shift in (-1, 1):
            day = str(dt.date.fromisoformat(iso(T0)[:10]) + dt.timedelta(days=shift))
            if os.path.exists(self.db):
                os.unlink(self.db)
            self.seed(self.times, day=day)
            code, out = self.run_db(["--hub", "--hub-db", self.db])
            self.assertEqual(code, 0, f"{shift}: {out}")

    def test_a_deleted_key_without_its_point_is_a_lost_point(self):
        self.seed(self.times[:-1], deleted=self.times[-1:])
        code, out = self.run_db(["--hub", "--hub-db", self.db])
        self.assertEqual(code, 1, out)
        self.assertIn("1 kept point(s) never reached the hub", out)

    def test_local_connection_is_read_only_on_a_writable_file(self):
        import hubdb
        self.seed(self.times)
        self.assertTrue(os.access(self.db, os.W_OK))
        conn = hubdb.connect_local(self.db)
        try:
            with self.assertRaises(sqlite3.OperationalError):
                conn.execute("DELETE FROM points")
        finally:
            conn.close()
        self.assertEqual(len(hubdb.rows("SELECT * FROM points", self.db)), len(self.times) + 1)

    def test_reading_a_wal_copy_creates_no_sidecar_files(self):
        import hubdb
        self.seed(self.times, wal=True)
        before = sorted(os.listdir(self.dbdir))
        self.assertEqual(len(hubdb.rows("SELECT * FROM points", self.db)), len(self.times) + 1)
        self.assertEqual(sorted(os.listdir(self.dbdir)), before)
        self.assertFalse(any(n.endswith(("-wal", "-shm")) for n in before), before)

    def test_special_characters_in_the_copy_path_open_that_file(self):
        import hubdb
        for name in ("copy#2.sqlite", "a?b c%41.sqlite"):
            path = os.path.join(self.dbdir, name)
            self.seed(self.times, db=path)
            self.assertEqual(len(hubdb.rows("SELECT * FROM points", path)), len(self.times) + 1, name)
        self.assertEqual(sorted(os.listdir(self.dbdir)), sorted(["a?b c%41.sqlite", "copy#2.sqlite"]))

    def ssh_stub(self):
        """A stand-in ssh that records its arguments and runs the generated remote command with a pass-through sudo."""
        bindir = os.path.join(self.dbdir, "bin")
        os.mkdir(bindir)
        Path(bindir, "sudo").write_text('#!/bin/sh\n[ "$1" = "-n" ] || exit 99\nshift\nexec "$@"\n', encoding="utf-8")
        os.chmod(Path(bindir, "sudo"), 0o755)
        record = os.path.join(self.dbdir, "ssh-args")
        stub = os.path.join(self.dbdir, "ssh-stub")
        Path(stub).write_text(f'#!/bin/sh\nprintf "%s\\n" "$@" > {record}\n[ "$1" = "--" ] || exit 98\nshift 2\n'
                              f'PATH={bindir}:$PATH exec sh -c "$1"\n', encoding="utf-8")
        os.chmod(stub, 0o755)
        return stub, record

    def test_ssh_route_runs_the_generated_command_readonly_on_the_hub_host(self):
        import hubdb
        for name in ("hub.sqlite", "copy#2.sqlite"):
            path = os.path.join(self.dbdir, name)
            if not os.path.exists(path):
                self.seed(self.times, db=path)
        stub, record = self.ssh_stub()
        for name in ("hub.sqlite", "copy#2.sqlite"):
            path = os.path.join(self.dbdir, name)
            code, out = self.run_db(env={"TRACKEX_HUB_SSH": stub, "TRACKEX_HUB_DB": "", "TRACKEX_HUB_DB_PATH": path})
            self.assertEqual(code, 0, out)
            args = Path(record).read_text(encoding="utf-8").split("\n")
            self.assertEqual(args[:2], ["--", "trackex-hub"])
            self.assertEqual(args[2], hubdb.remote_command(path))
            for part in ("sudo -n sqlite3", "-init /dev/null", "-readonly", "?mode=ro"):
                self.assertIn(part, args[2])

    def test_empty_values_survive_the_ssh_route(self):
        import hubdb
        conn = sqlite3.connect(self.db)
        conn.execute("CREATE TABLE t (a TEXT, b TEXT)")
        conn.executemany("INSERT INTO t VALUES (?, ?)", [("", ""), ("x", ""), ("", "y")])
        conn.commit()
        conn.close()
        stub, _ = self.ssh_stub()
        with mock.patch.dict(os.environ, {"TRACKEX_HUB_SSH": stub, "TRACKEX_HUB_DB": "", "TRACKEX_HUB_DB_PATH": self.db}):
            self.assertEqual(hubdb.rows("SELECT a, b FROM t ORDER BY rowid"), [("", ""), ("x", ""), ("", "y")])
            self.assertEqual(hubdb.rows("SELECT a FROM t WHERE a = 'none'"), [])

    def test_ssh_failure_is_unusable_input_and_echoes_nothing(self):
        self.seed(self.times)
        stub = os.path.join(self.dbdir, "ssh-fail")
        Path(stub).write_text('#!/bin/sh\necho "50.123456,10.654321 synthetic" >&2\necho "50.123456" \nexit 1\n', encoding="utf-8")
        os.chmod(stub, 0o755)
        code, out = self.run_db(env={"TRACKEX_HUB_SSH": stub, "TRACKEX_HUB_DB": "", "TRACKEX_HUB_DB_PATH": self.db})
        self.assertEqual(code, 2)
        self.assertIn("hub database read failed over ssh (exit 1)", out)
        self.assertNotIn("50.123", out)
        self.assertNotIn("Traceback", out)

    def test_host_starting_with_a_dash_is_refused_before_ssh_runs(self):
        self.seed(self.times)
        stub = os.path.join(self.dbdir, "ssh-never")
        marker = os.path.join(self.dbdir, "ran")
        Path(stub).write_text(f"#!/bin/sh\ntouch {marker}\n", encoding="utf-8")
        os.chmod(stub, 0o755)
        code, out = self.run_db(env={"TRACKEX_HUB_SSH": stub, "TRACKEX_HUB_DB": "", "TRACKEX_HUB_SSH_HOST": "-V"})
        self.assertEqual(code, 2)
        self.assertIn("not a usable host name", out)
        self.assertFalse(os.path.exists(marker))


class DaysAroundTests(unittest.TestCase):
    def points(self, *times):
        return [report.Event(t, "watch", "7", "abc1234", "fix", {"ts": round(t * 1000)}, "test") for t in times]

    def at(self, text):
        return report.parse_time(text)

    def test_dates_on_either_side_of_every_point(self):
        cases = {
            "empty": ([], set()),
            "one day, repeated points": (["2026-06-14T07:00:00Z", "2026-06-14T07:00:00Z", "2026-06-14T07:00:01Z"],
                                         {"2026-06-13", "2026-06-14", "2026-06-15"}),
            "midnight": (["2026-06-14T23:59:59.999Z", "2026-06-15T00:00:00Z"],
                         {"2026-06-13", "2026-06-14", "2026-06-15", "2026-06-16"}),
            "epoch": (["1969-12-31T23:59:59.999Z", "1970-01-01T00:00:00Z"],
                      {"1969-12-30", "1969-12-31", "1970-01-01", "1970-01-02"}),
            "leap day": (["2028-02-29T12:00:00Z"], {"2028-02-28", "2028-02-29", "2028-03-01"}),
            "no leap day": (["2026-02-28T12:00:00Z"], {"2026-02-27", "2026-02-28", "2026-03-01"}),
            "unsorted outings": (["2026-06-20T08:00:00Z", "2026-06-14T08:00:00Z", "2026-06-20T09:00:00Z"],
                                 {"2026-06-13", "2026-06-14", "2026-06-15", "2026-06-19", "2026-06-20", "2026-06-21"}),
        }
        for name, (times, expected) in cases.items():
            with self.subTest(name):
                self.assertEqual(report.days_around(self.points(*map(self.at, times))), expected)

    def test_consecutive_fixes_on_one_day_expand_its_dates_once(self):
        points = self.points(*(T0 + i for i in range(1000)), *(T0 + 86400 + i for i in range(1000)))
        with mock.patch.object(report.dt, "timedelta", wraps=dt.timedelta) as built:
            dates = report.days_around(points)
        self.assertEqual(dates, {"2026-06-13", "2026-06-14", "2026-06-15", "2026-06-16"})
        self.assertLessEqual(built.call_count, 6)


class ZoneSleepTests(LogDirTest):
    def stay(self, log, start, *, second_fix=False, exit_m=100.0, leave=True, after=True, placing_after=False):
        inside = north(PHONE, 50)
        if not placing_after:
            log.fix(start, inside, kept=False)
        log.add(start + 1, "watch", "zone", transition="enter", lat=PHONE[0], lon=PHONE[1], radius_m=200.0)
        if placing_after:
            log.fix(start + 5, inside, kept=False)
        log.fix(start + 30, inside, kept=False, full_accuracy=False)
        if second_fix:
            log.fix(start + 60, inside, kept=False)
        if leave:
            log.add(start + 100, "watch", "zone", transition="exit", lat=PHONE[0], lon=PHONE[1], radius_m=200.0)
        if after:
            log.fix(start + 110, north(PHONE, 200 + exit_m))

    def test_passing_stay(self):
        log = Log()
        self.stay(log, T0, exit_m=149)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 0, out)
        self.assertIn("PASS stay 1", out)

    def test_second_full_accuracy_fix_inside_fails(self):
        log = Log()
        self.stay(log, T0, second_fix=True)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 1)
        self.assertIn("FAIL stay 1: GPS sleep: 1 full-accuracy fix(es) inside the zone", out)

    def test_second_stay_in_the_same_zone_with_the_placing_fix_after_enter_passes(self):
        log = Log()
        self.stay(log, T0, exit_m=50)
        self.stay(log, T0 + 1000, exit_m=50, placing_after=True)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 0, out)
        self.assertIn("PASS stay 1", out)
        self.assertIn("PASS stay 2", out)

    def test_second_fix_in_a_repeated_stay_fails_only_that_stay(self):
        log = Log()
        self.stay(log, T0, exit_m=50)
        self.stay(log, T0 + 1000, exit_m=50, placing_after=True, second_fix=True)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 1)
        self.assertIn("PASS stay 1", out)
        self.assertIn("FAIL stay 2: GPS sleep: 1 full-accuracy fix(es) inside the zone", out)

    def test_stay_without_exit_ends_at_the_next_enter(self):
        log = Log()
        self.stay(log, T0, leave=False, after=False)
        self.stay(log, T0 + 1000, exit_m=50, placing_after=True)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 1)
        self.assertIn("FAIL stay 1: recovery: no zone exit line", out)
        self.assertNotIn("FAIL stay 1: GPS sleep", out)
        self.assertIn("PASS stay 2", out)

    def test_first_point_after_leaving_151_m_from_the_edge_fails(self):
        log = Log()
        self.stay(log, T0, exit_m=151)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 1)
        self.assertIn("FAIL stay 1: recovery: first point after leaving 151.0 m from the zone edge", out)

    def test_absent_exit_or_point_fails(self):
        log = Log()
        self.stay(log, T0, after=False)
        self.stay(log, T0 + 1000, leave=False, after=False)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 1)
        self.assertIn("FAIL stay 1: recovery: no kept point after leaving", out)
        self.assertIn("FAIL stay 2: recovery: no zone exit line", out)

    def test_logs_without_a_stay_fail(self):
        log = Log()
        log.fix(T0, PHONE)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 1)
        self.assertIn("FAIL no zone stay", out)


class SummaryLineZoneSleepTests(LogDirTest):
    """New logs: raw fix lines only for kept points, a per-minute fix_summary line for the rest."""

    def stay(self, log, start, *, in_zone=0, summary=True, exit_m=100.0):
        log.add(start + 1, "watch", "zone", transition="enter", lat=PHONE[0], lon=PHONE[1], radius_m=200.0)
        if summary:
            log.summary(start + 60, gps=3, full_in_zone=in_zone, window_s=59.0)
        log.add(start + 100, "watch", "zone", transition="exit", lat=PHONE[0], lon=PHONE[1], radius_m=200.0)
        log.fix(start + 110, north(PHONE, 200 + exit_m))

    def test_no_full_accuracy_fix_inside_passes(self):
        log = Log()
        self.stay(log, T0)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 0, out)
        self.assertIn("PASS stay 1", out)

    def test_full_accuracy_fixes_inside_fail_from_the_summary_count(self):
        log = Log()
        self.stay(log, T0, in_zone=2)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 1)
        self.assertIn("FAIL stay 1: GPS sleep: 2 full-accuracy fix(es) inside the zone", out)

    def test_missing_or_malformed_full_accuracy_count_fails(self):
        for counter in (None, False, -1, 0.5, "0"):
            with self.subTest(counter=counter), tempfile.TemporaryDirectory() as directory:
                log = Log()
                self.stay(log, T0, in_zone=counter)
                if counter is None:
                    fields = next(line["fields"] for line in log.lines if line["fields"].get("event") == "fix_summary")
                    del fields["full_in_zone"]
                log.write(directory)
                code, out = run(["zone-sleep", "--logs", directory])
                self.assertEqual(code, 1, out)
                self.assertIn("GPS sleep: missing or invalid full_in_zone", out)

    def test_incomplete_counts_do_not_hide_the_measured_exit_distance(self):
        log = Log()
        self.stay(log, T0, in_zone=2)
        log.summary(T0 + 90, gps=3, full_in_zone=None, window_s=30.0)
        log.write(self.dir)

        code, out = run(["summary", self.dir])

        self.assertEqual(code, 0, out)
        self.assertIn("unknown number of full-accuracy fixes inside after placement", out)
        self.assertIn("worst first point after leaving 100.0 m from the edge, bar 150 m: pass", out)

    def test_missing_summary_and_position_do_not_pass_the_exit_distance_bar(self):
        log = Log()
        log.summary(T0 - 100, gps=3, full_in_zone=0)
        self.stay(log, T0, summary=False)
        fields = next(line["fields"] for line in log.lines if line["fields"].get("kept") is True)
        del fields["lat"], fields["lon"]
        log.write(self.dir)

        code, out = run(["summary", self.dir])

        self.assertEqual(code, 0, out)
        self.assertIn("worst first point after leaving unmeasured, bar 150 m: unmeasured for 1 of 1 stays", out)

    def test_summary_prints_an_unmeasured_first_point_as_unmeasured(self):
        log = Log()
        log.add(T0, "watch", "session", event="outing_start", outing="bare", mechanism="A")
        log.add(T0 + 0.5, "watch", "session", event="tracking_start", trigger="auto", touches=0)
        times = [T0 + 10 + i * 20 for i in range(4)]
        for t in times:
            log.add(t, "watch", "fix", ts=round(t * 1000), speed=5.0, accuracy=5.0, kept=True, full_accuracy=True,
                    source="gps")
        log.add(times[-1] + 1, "watch", "session", event="outing_end", outing="bare")
        log.write(self.dir)
        code, out = run(["summary", self.dir])
        self.assertEqual(code, 0, out)
        self.assertIn("worst first point unmeasured, bar 300 m: unmeasured for 1 of 1 outings", out)

    def test_summary_prints_an_unmeasured_recovery_as_unmeasured_and_a_breach_as_fail(self):
        # A stripped export (round 3 on): the stay passes, its recovery distance cannot be measured (round 4 low 2).
        log = Log()
        log.add(T0 + 1, "watch", "zone", transition="enter")
        log.summary(T0 + 60, gps=3, full_in_zone=0, window_s=59.0)
        log.add(T0 + 100, "watch", "zone", transition="exit")
        log.add(T0 + 110, "watch", "fix", ts=round((T0 + 110) * 1000), speed=5.0, accuracy=5.0, kept=True,
                full_accuracy=True, source="gps")
        log.write(self.dir)
        code, out = run(["summary", self.dir])
        self.assertEqual(code, 0, out)
        self.assertIn("worst first point after leaving unmeasured, bar 150 m: unmeasured for 1 of 1 stays", out)
        self.assertNotIn("bar 150 m: fail", out)

        with tempfile.TemporaryDirectory() as directory:
            log = Log()
            self.stay(log, T0, exit_m=200.0)
            log.write(directory)
            code, out = run(["summary", directory])
            self.assertIn("worst first point after leaving 200.0 m from the edge, bar 150 m: fail", out)

    def test_zone_lines_without_a_centre_measure_recovery_from_the_fix_line(self):
        # What builds from round 2 on write: radius only on zone lines, the distance to the edge on fix lines.
        for edge, verdict in ((100.0, "PASS stay 1"), (200.0, "FAIL stay 1: recovery: first point after leaving 200.0 m")):
            with self.subTest(edge=edge), tempfile.TemporaryDirectory() as directory:
                log = Log()
                log.add(T0 + 1, "watch", "zone", transition="enter", radius_m=200.0)
                log.summary(T0 + 60, gps=3, full_in_zone=0, window_s=59.0)
                log.add(T0 + 100, "watch", "zone", transition="exit", radius_m=200.0)
                log.fix(T0 + 110, north(PHONE, 200 + edge))
                fields = log.lines[-1]["fields"]
                fields["zone_edge_m"] = edge
                log.write(directory)
                code, out = run(["zone-sleep", "--logs", directory])
                self.assertIn(verdict, out)

    def test_a_log_without_positions_reports_what_it_could_not_measure(self):
        # What builds from round 3 on write: no coordinate and no zone field on any line.
        log = Log()
        log.add(T0, "watch", "session", event="outing_start", outing="bare", mechanism="A")
        log.add(T0 + 0.5, "watch", "session", event="tracking_start", trigger="auto", touches=0)
        times = [T0 + 10 + i * 20 for i in range(4)]
        for t in times:
            log.add(t, "watch", "fix", ts=round(t * 1000), speed=5.0, accuracy=5.0, kept=True, full_accuracy=True,
                    source="gps")
        log.add(times[-1] + 1, "watch", "session", event="outing_end", outing="bare")
        log.deliver(times[-1] + 2, times)
        log.add(T0 + 501, "watch", "zone", transition="enter")
        log.add(T0 + 600, "watch", "zone", transition="exit")
        log.add(T0 + 610, "watch", "fix", ts=round((T0 + 610) * 1000), speed=5.0, accuracy=5.0, kept=True,
                full_accuracy=True, source="gps")
        code, out = self.check(log)
        self.assertEqual(code, 0, out)
        self.assertIn("PASS outing bare", out)
        self.assertIn("unmeasured (no positions in the log): first point", out)
        code, out = run(["zone-sleep", "--logs", self.dir])
        self.assertIn("PASS stay 1", out)
        self.assertIn("unmeasured (no positions in the log): GPS sleep, recovery", out)

    def test_summary_of_another_stay_is_not_counted(self):
        log = Log()
        log.summary(T0 - 100, gps=5, full_in_zone=4, window_s=60.0)
        self.stay(log, T0)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 0, out)

    def test_an_older_legacy_stay_keeps_its_per_fix_evidence(self):
        log = Log()
        # Stay 1 predates the summaries: per-fix lines only, one full-accuracy fix after the placing one.
        log.add(T0 + 1, "watch", "zone", transition="enter", lat=PHONE[0], lon=PHONE[1], radius_m=200.0)
        log.fix(T0 + 2, PHONE)
        log.fix(T0 + 30, PHONE)
        log.add(T0 + 100, "watch", "zone", transition="exit", lat=PHONE[0], lon=PHONE[1], radius_m=200.0)
        log.fix(T0 + 110, north(PHONE, 300))
        for line in log.lines:
            line["build"] = "6"
        self.stay(log, T0 + 1000)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 1, out)
        self.assertIn("FAIL stay 1: GPS sleep: 1 full-accuracy fix(es) inside the zone", out)
        self.assertNotIn("no fix_summary line covers", out)
        self.assertIn("PASS stay 2", out)

    def test_stay_with_no_summary_line_fails(self):
        log = Log()
        log.summary(T0 - 100, gps=5)
        self.stay(log, T0, summary=False)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 1)
        self.assertIn("FAIL stay 1: GPS sleep: no fix_summary line covers the stay", out)

    def test_raw_fixes_are_ignored_once_summaries_exist(self):
        log = Log()
        self.stay(log, T0)
        log.fix(T0 + 50, north(PHONE, 50), kept=False)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 0, out)

    def test_output_never_prints_a_coordinate(self):
        log = Log()
        self.stay(log, T0, in_zone=1)
        _, out = self.check(log, "zone-sleep")
        self.assertNotIn(str(PHONE[0]), out)


class NewVocabularySummaryTests(LogDirTest):
    def test_q5_counts_summary_lines_and_not_the_kept_raw_lines_again(self):
        log = Log()
        log.add(T0, "watch", "session", event="phase", phase=1, mechanism="A")
        log.summary(T0 + 10, gps=40, phone=2)
        log.summary(T0 + 70, gps=30)
        log.fix(T0 + 20, PHONE)
        log.write(self.dir)
        code, out = run(["summary", self.dir])
        self.assertEqual(code, 0, out)
        self.assertIn("Q5: watch fixes by source: gps 70, phone 2", out)

    def test_q5_still_counts_raw_lines_of_old_logs(self):
        log = Log()
        log.fix(T0, PHONE)
        log.fix(T0 + 1, PHONE, source="phone")
        log.write(self.dir)
        _, out = run(["summary", self.dir])
        self.assertIn("Q5: watch fixes by source: gps 1, phone 1", out)

    def test_q5_counts_old_fixes_alongside_newer_summaries(self):
        log = Log()
        log.add(T0, "watch", "fix", source="phone")
        log.lines[-1]["build"] = "6"
        log.summary(T0 + 10, gps=3)
        log.add(T0 + 11, "watch", "fix", source="gps")
        log.write(self.dir)
        code, out = run(["summary", self.dir])
        self.assertEqual(code, 0, out)
        self.assertIn("Q5: watch fixes by source: gps 3, phone 1", out)

    def test_q5_counts_a_fix_once_when_its_summary_falls_in_the_next_phase(self):
        log = Log()
        log.add(T0, "watch", "session", event="phase", phase=1)
        log.fix(T0 + 59.999, PHONE)  # kept by a build whose first summary is in phase 2
        log.add(T0 + 60, "watch", "session", event="phase", phase=2)
        log.summary(T0 + 60, gps=1)  # a line at the marker's time belongs to the new phase
        log.write(self.dir)
        code, out = run(["summary", self.dir])
        self.assertEqual(code, 0, out)
        sections = phase_sections(out)
        self.assertIn("Q5: no data\n", sections["1"])
        self.assertIn("Q5: watch fixes by source: gps 1\n", sections["2"])

    def test_q5_keeps_legacy_fixes_in_their_own_phase_beside_a_summarising_build(self):
        log = Log()

        def legacy(t, build, commit):
            log.fix(t, PHONE, source="phone")
            log.lines[-1].update(build=build, commit=commit)

        log.add(T0, "watch", "session", event="phase", phase=1)
        log.summary(T0 + 10, gps=2)
        legacy(T0 + 20, "6", "abc1234")
        log.fix(T0 + 59, PHONE)
        log.add(T0 + 60, "watch", "session", event="phase", phase=2)
        log.summary(T0 + 61, gps=1)
        legacy(T0 + 70, "7", "def5678")  # the same build number from another commit is another build
        log.add(T0 + 120, "watch", "session", event="phase", phase=3)
        log.fix(T0 + 121, PHONE)  # no later summary: a raw line of a summarising build is still not counted
        legacy(T0 + 122, "6", "abc1234")
        for name, lines in (("full", log.lines), ("exported", exported(log.lines))):
            with self.subTest(name):
                write_lines(Path(self.dir) / "watch.jsonl", lines)
                code, out = run(["summary", self.dir])
                self.assertEqual(code, 0, out)
                sections = phase_sections(out)
                self.assertIn("Q5: watch fixes by source: gps 2, phone 1\n", sections["1"])
                self.assertIn("Q5: watch fixes by source: gps 1, phone 1\n", sections["2"])
                self.assertIn("Q5: watch fixes by source: phone 1\n", sections["3"])

    def test_q2_and_q6_use_presence_lines(self):
        log = Log()
        log.add(T0, "watch", "session", event="tracking_start", trigger="auto", touches=0, mechanism="A")
        log.add(T0 + 1, "watch", "session", event="presence_ping", id="p1", queued=True)
        log.add(T0 + 2, "watch", "session", event="presence_end", outcome="phone_nearby", waited_s=1.5)
        log.add(T0 + 3, "watch", "session", event="presence_end", outcome="takeover", waited_s=30.0)
        log.add(T0 + 4, "phone", "heartbeat", direction="presence_ping", id="p1", age_s=2.0, app_state="not_running")
        log.deliver(T0 + 5, [], app_state="background")
        log.write(self.dir)
        _, out = run(["summary", self.dir])
        self.assertIn("Q2: 1 automatic tracking starts; presence waits: phone_nearby 1, takeover 1", out)
        # A line without `answered`, as older builds wrote it, proves the ping arrived, not that it was answered.
        self.assertIn("Q6: 1 transfers, 0 woke a not-running app; 0 of 0 kept points delivered exactly once; "
                      "1 presence pings received, 1 woke a not-running app; answers: 0 queued, 0 failed, 1 unknown", out)

    def test_q6_counts_an_answer_only_when_the_phone_queued_one(self):
        cases = {
            "answered": ([True], "1 queued, 0 failed, 0 unknown"),
            "failed": ([False], "0 queued, 1 failed, 0 unknown"),
            "no field": ([None], "0 queued, 0 failed, 1 unknown"),
            "not a boolean": (["true"], "0 queued, 0 failed, 1 unknown"),
            "mixed": ([True, False, None, True], "2 queued, 1 failed, 1 unknown"),
        }
        for name, (answers, expected) in cases.items():
            for transfer in (False, True):
                with self.subTest(name, transfer=transfer), tempfile.TemporaryDirectory() as directory:
                    log = Log()
                    for i, answer in enumerate(answers):
                        fields = {} if answer is None else {"answered": answer}
                        log.add(T0 + i, "phone", "heartbeat", direction="presence_ping", id=f"ping-{i}", age_s=2.0,
                                app_state="background" if i else "not_running", **fields)
                    if transfer:
                        log.fix(T0 + 10, PHONE)
                        log.deliver(T0 + 11, [T0 + 10])
                    log.write(directory)
                    code, out = run(["summary", directory])
                    self.assertEqual(code, 0, out)
                    delivered = ("1 transfers, 1 woke a not-running app; 1 of 1 kept points delivered exactly once; "
                                 if transfer else "")
                    self.assertIn(f"Q6: {delivered}{len(answers)} presence pings received, 1 woke a not-running app; "
                                  f"answers: {expected}\n", out)
                    self.assertNotIn("ping-0", out)

    def test_q6_answer_does_not_depend_on_the_heartbeat_sent_with_it(self):
        # The phone answers, then publishes its heartbeat, and either can fail alone.
        for answered, heartbeat, expected in ((False, {}, "0 queued, 1 failed, 0 unknown"),
                                              (True, {"failed": True, "error": "stub"}, "1 queued, 0 failed, 0 unknown")):
            with self.subTest(answered=answered), tempfile.TemporaryDirectory() as directory:
                log = Log()
                log.add(T0, "phone", "heartbeat", direction="presence_ping", id="p1", app_state="background",
                        answered=answered, **heartbeat)
                log.add(T0 + 1, "phone", "heartbeat", direction="sent", **heartbeat)
                log.write(directory)
                _, out = run(["summary", directory])
                self.assertIn(f"Q6: 1 presence pings received, 0 woke a not-running app; answers: {expected}\n", out)

    def test_outing_check_reads_new_events_and_ignores_summary_lines(self):
        log = Log()
        log.outing("o1", T0, [T0 + 10, T0 + 30])
        log.summary(T0 + 20, gps=2, full_in_zone=0)
        log.add(T0 + 5, "watch", "session", event="dormant_end", reason="phone_absent")
        code, out = self.check(log, "outing")
        self.assertEqual(code, 0, out)
        self.assertIn("PASS outing o1", out)


class SummaryTests(LogDirTest):
    def test_measured_values_per_phase(self):
        log = Log()
        log.add(T0 - 100, "watch", "session", event="phase", phase=1, mechanism="A")
        log.add(T0 - 90, "watch", "session", event="dormant_start")
        log.fix(T0 - 80, PHONE, source="phone", kept=False)
        log.add(T0 - 50, "watch", "session", event="phase", phase=2, mechanism="A")
        log.outing("o1", T0, [T0 + 10, T0 + 30], first_m=250)
        log.add(T0 + 40, "watch", "session", event="dormant_end", reason="phone_absent")
        log.add(T0 + 45, "watch", "wake", task="refresh", fix_obtained=True)
        log.add(T0 + 500, "watch", "session", event="phase", phase=6)
        log.add(T0 + 510, "phone", "session", event="exit_in_background", lat=PHONE[0], lon=PHONE[1])
        log.add(T0 + 900, "phone", "launch", reason="location", lat=north(PHONE, 420)[0], lon=PHONE[1])
        log.add(T0 + 1000, "watch", "session", event="phase", phase=7)
        log.write(self.dir)
        code, out = run(["summary", self.dir])
        self.assertEqual(code, 0, out)
        self.assert_phase_values(out)
        self.assertIn("watch: build 7 commit abc1234", out)
        # Each assertion must be bound to its own section: the same text in the following phase does not count.
        following = {"1": "2", "2": "6", "6": "7"}
        for phase, expected in self.PHASE_VALUES:
            with self.subTest(phase=phase, expected=expected):
                head, *sections = out.split("\n\n")
                by_phase = {section.split()[1]: section.rstrip("\n").split("\n") for section in sections}
                line = next(line for line in by_phase[phase] if expected in line)
                by_phase[phase].remove(line)
                by_phase[following[phase]].append(line)
                moved = "\n\n".join([head, *("\n".join(lines) for lines in by_phase.values())])
                self.assertIn(expected, moved)
                with self.assertRaises(AssertionError):
                    self.assert_phase_values(moved)

    PHASE_VALUES = (
        ("1", "Q1: 1 dormant sessions started; ended: none ended"),
        ("1", "Q5: watch fixes by source: phone 1"),
        ("1", "Q2: no data"),
        ("2", "Q1: 0 dormant sessions started; ended: phone_absent 1"),
        ("2", "worst first point 250.0 m, bar 300 m: pass"),
        ("2", "Q3: 1 of 1 refresh tasks obtained a fix"),
        ("2", "Q6: 1 transfers, 1 woke a not-running app; 2 of 2 kept points delivered exactly once"),
        ("6", "Q9: moved before relaunch: 420.0 m"),
    )

    def assert_phase_values(self, out):
        sections = phase_sections(out)
        for phase, expected in self.PHASE_VALUES:
            self.assertIn(expected, sections[phase])

    def test_relaunch_without_a_logged_position_is_not_reported_as_missing(self):
        log = Log()
        log.add(T0, "phone", "session", event="exit_in_background")
        log.add(T0 + 390, "phone", "launch", reason="location")
        log.add(T0 + 900, "phone", "session", event="exit_in_background")
        log.write(self.dir)
        code, out = run(["summary", self.dir])
        self.assertEqual(code, 0, out)
        self.assertIn("Q9: moved before relaunch: relaunched, distance not collected, no relaunch", out)


class ExportDedupTests(LogDirTest):
    def logs(self):
        log = Log()
        log.outing("o1", T0, [T0 + 10 + i * 20 for i in range(6)])
        watch = [line for line in log.lines if line["device"] == "watch"]
        phone = [line for line in log.lines if line["device"] == "phone"]
        return watch, phone

    def test_direct_logs_and_both_exports_count_once_in_either_order(self):
        watch, phone = self.logs()
        results = []
        for direct, export in (("a", "b"), ("b", "a")):
            with self.subTest(direct=direct), tempfile.TemporaryDirectory() as directory:
                write_lines(Path(directory, direct, "watch.jsonl"), watch)
                write_lines(Path(directory, direct, "phone.jsonl"), phone)
                write_lines(Path(directory, export, "watch-export.jsonl"), exported(watch))
                write_lines(Path(directory, export, "phone-export.jsonl"), exported(phone))
                code, out = run(["outing", "--logs", directory])
                self.assertEqual(code, 0, out)
                self.assertIn("PASS outing o1: 0 touches, 6 kept points, first point 100.0 m", out)
                self.assertIn("1 of 1 outings pass", out)
                events = report.load_events([directory])
                self.assertEqual(len(events), len(watch) + len(phone))
                results.append(run(["summary", directory]))
        self.assertEqual(results[0], results[1])

    def test_a_real_committed_duplicate_still_fails_beside_exports(self):
        watch, phone = self.logs()
        again = dict(phone[0], t=iso(T0 + 500))
        for name, repeat in (("later", again), ("identical line", phone[0])):
            with self.subTest(name), tempfile.TemporaryDirectory() as directory:
                write_lines(Path(directory, "watch.jsonl"), watch)
                write_lines(Path(directory, "phone.jsonl"), phone + [repeat])
                write_lines(Path(directory, "export.jsonl"), exported(watch + phone))
                code, out = run(["outing", "--logs", directory])
                self.assertEqual(code, 1, out)
                self.assertIn("6 kept point(s) reached the phone twice", out)

    def test_lines_with_different_positions_or_value_types_stay_apart(self):
        log = Log()
        log.add(T0, "phone", "launch", lat=50.0)
        log.add(T0, "phone", "launch", lat=51.0)
        log.add(T0, "phone", "alert", flag=True)
        log.add(T0, "phone", "alert", flag=1)
        write_lines(Path(self.dir, "a.jsonl"), log.lines[::2])
        write_lines(Path(self.dir, "b.jsonl"), log.lines[1::2])
        write_lines(Path(self.dir, "c.jsonl"), exported(log.lines[:1]))
        self.assertEqual(len(report.load_events([self.dir])), 4)


class RecoveryBoundTests(LogDirTest):
    def lines(self, log, start, *, recover):
        log.add(start, "watch", "zone", transition="enter", lat=PHONE[0], lon=PHONE[1], radius_m=200.0)
        log.add(start + 100, "watch", "zone", transition="exit", lat=PHONE[0], lon=PHONE[1], radius_m=200.0)
        if recover is not None:
            log.fix(start + recover, north(PHONE, 300))

    def test_a_later_stay_does_not_supply_an_earlier_recovery(self):
        log = Log()
        self.lines(log, T0, recover=None)
        self.lines(log, T0 + 1000, recover=110)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 1, out)
        self.assertIn("FAIL stay 1: recovery: no kept point after leaving", out)
        self.assertIn("PASS stay 2", out)

    def test_a_fix_at_the_exit_time_counts_even_when_the_next_entry_shares_it(self):
        log = Log()
        self.lines(log, T0, recover=100)
        self.lines(log, T0 + 100, recover=110)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 0, out)
        self.assertIn("2 of 2 stays pass", out)


class BuildEvidenceTests(LogDirTest):
    def lines(self, log, start, build, *, summary=False, raw=0, exit_build=None):
        def add(t, kind, by=build, **fields):
            log.add(t, "watch", kind, **fields)
            log.lines[-1]["build"] = by

        add(start + 1, "zone", transition="enter", lat=PHONE[0], lon=PHONE[1], radius_m=200.0)
        for i in range(raw):
            add(start + 2 + i, "fix", lat=PHONE[0], lon=PHONE[1], full_accuracy=True, kept=False)
        if summary:
            add(start + 60, "session", event="fix_summary", full_in_zone=0, window_s=59.0)
        add(start + 100, "zone", by=exit_build or build, transition="exit")
        add(start + 110, "fix", by=exit_build or build, ts=round((start + 110) * 1000), kept=True,
            zone_edge_m=10.0)

    def verdicts(self, *stays):
        log = Log()
        for i, (build, kwargs) in enumerate(stays):
            self.lines(log, T0 + i * 1000, build, **kwargs)
        with tempfile.TemporaryDirectory() as directory:
            log.write(directory)
            return run(["zone-sleep", "--logs", directory])

    def test_upgrade_and_rollback_keep_each_builds_own_evidence(self):
        old, new = ("6", {"raw": 1}), ("7", {"summary": True})
        for name, stays in (("upgrade", (old, new)), ("rollback", (new, old)), ("mixed", (old, new, old, new))):
            with self.subTest(name):
                code, out = self.verdicts(*stays)
                self.assertEqual(code, 0, out)

    def test_an_unrelated_summary_does_not_change_another_builds_verdict(self):
        for name, stays in (("before", (("7", {"summary": True}), ("6", {"raw": 2}))),
                            ("after", (("6", {"raw": 2}), ("7", {"summary": True})))):
            with self.subTest(name):
                code, out = self.verdicts(*stays)
                self.assertEqual(code, 1, out)
                self.assertIn("1 full-accuracy fix(es) inside the zone", out)
                self.assertNotIn("no fix_summary line", out)

    def test_the_same_build_with_another_commit_is_another_build(self):
        log = Log()
        self.lines(log, T0, "7", raw=1)
        for line in log.lines:
            line["commit"] = "0000000"
        self.lines(log, T0 + 1000, "7", summary=True)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 0, out)

    def test_a_same_build_gap_fails_before_and_after_the_first_summary(self):
        gap, covered = ("7", {}), ("7", {"summary": True})
        for name, stays, failed in (("before", (gap, covered), 1), ("after", (covered, gap), 2)):
            with self.subTest(name):
                code, out = self.verdicts(*stays)
                self.assertEqual(code, 1, out)
                self.assertIn(f"FAIL stay {failed}: GPS sleep: no fix_summary line covers the stay", out)
                self.assertIn("1 of 2 stays pass", out)

    def test_a_stay_spanning_an_upgrade_counts_the_older_fix_lines(self):
        log = Log()
        self.lines(log, T0, "6", raw=2, exit_build="7")
        log.add(T0 + 60, "watch", "session", event="fix_summary", full_in_zone=0, window_s=30.0)
        code, out = self.check(log, "zone-sleep")
        self.assertEqual(code, 1, out)
        self.assertIn("1 full-accuracy fix(es) inside the zone", out)
        self.assertNotIn("no fix_summary line", out)


class PreparedEvidenceTests(LogDirTest):
    def history(self):
        log = Log()
        zone = {"lat": PHONE[0], "lon": PHONE[1], "radius_m": 200.0}
        for i in range(8):
            start = T0 + i * 1000
            log.add(start, "watch", "zone", transition="enter", **zone)
            log.summary(start + 60, full_in_zone=1 if i == 2 else 0, window_s=59.0)
            if i != 4:  # stay 5 has no exit
                log.add(start + 100, "watch", "zone", transition="exit", **zone)
            if i != 6:  # stay 7 has no recovery
                log.fix(start + 110, north(PHONE, 250))
        return log

    EXPECTED = ["PASS stay 1: first point after leaving 50.0 m from the edge",
                "PASS stay 2: first point after leaving 50.0 m from the edge",
                "FAIL stay 3: GPS sleep: 1 full-accuracy fix(es) inside the zone after the one that placed the "
                "watch inside (from fix_summary lines)",
                "PASS stay 4: first point after leaving 50.0 m from the edge",
                "FAIL stay 5: recovery: no zone exit line",
                "PASS stay 6: first point after leaving 50.0 m from the edge",
                "FAIL stay 7: recovery: no kept point after leaving",
                "PASS stay 8: first point after leaving 50.0 m from the edge",
                "5 of 8 stays pass"]

    def test_the_lists_are_built_once_for_each_command(self):
        self.history().write(self.dir)
        # The summary also lists the one phase's own summary lines (Q5) and kept points (Q6).
        for command, argv, builds in (("zone-sleep", ["zone-sleep", "--logs", self.dir], 1),
                                      ("summary", ["summary", self.dir], 2)):
            with self.subTest(command), \
                    mock.patch.object(report, "fix_summaries", wraps=report.fix_summaries) as summaries, \
                    mock.patch.object(report, "kept_points", wraps=report.kept_points) as points:
                run(argv)
                self.assertEqual((summaries.call_count, points.call_count), (builds, builds))

    def test_unsorted_and_repeated_input_gives_the_same_full_results(self):
        lines = self.history().lines
        shuffled = list(lines)
        random.Random(1).shuffle(shuffled)
        for name, content in (("sorted", lines), ("reversed", lines[::-1]), ("shuffled", shuffled)):
            with self.subTest(name), tempfile.TemporaryDirectory() as directory:
                write_lines(Path(directory, "a.jsonl"), content)
                write_lines(Path(directory, "b.jsonl"), lines)  # every event a second time
                code, out = run(["zone-sleep", "--logs", directory])
                self.assertEqual((code, out.splitlines()), (1, self.EXPECTED))

    def test_appended_events_appear_on_the_next_run(self):
        self.history().write(self.dir)
        self.assertIn("5 of 8 stays pass", run(["zone-sleep", "--logs", self.dir])[1])
        more = Log()
        more.fix(T0 + 6110, north(PHONE, 250))
        more.write(self.dir)
        self.assertIn("6 of 8 stays pass", run(["zone-sleep", "--logs", self.dir])[1])


class FalseStartSummaryTests(LogDirTest):
    home_start = OutingTests.home_start

    def both(self, walk=True, **kwargs):
        with tempfile.TemporaryDirectory() as directory:
            log = Log()
            self.home_start(log, "home", T0, **kwargs)
            if walk:
                log.outing("walk", T0 + 5000, [T0 + 5010 + i * 20 for i in range(6)])
            log.write(directory)
            return run(["outing", "--logs", directory]), run(["summary", directory])[1]

    def test_both_commands_agree_on_each_kind_of_proximity_evidence(self):
        cases = {"proven": ({}, True), "proven without distance": ({"distance": None, "proven": True}, True),
                 "unproven": ({"distance": None, "proven": False}, False),
                 "stale": ({"ages": (75.0, 75.0)}, False), "absent": ({"distance": None}, False)}
        for name, (kwargs, false) in cases.items():
            with self.subTest(name):
                (code, outing), summary = self.both(**kwargs)
                self.assertEqual((code, "FALSE START outing home" in outing), (0 if false else 1, false), outing)
                bar = ("A outings 1, worst first point 100.0 m, bar 300 m: pass; 1 false start(s) left out"
                       if false else "A outings 2, worst first point 100.0 m, bar 300 m: fail")
                self.assertIn(bar, summary)

    def test_a_genuine_outing_without_its_first_point_still_fails_the_bar(self):
        log = Log()
        log.outing("lost", T0, [])
        code, out = self.check(log, "outing")
        self.assertEqual(code, 1, out)
        self.assertIn("bar 300 m: fail", run(["summary", self.dir])[1])


class PhaseDeliveryTests(LogDirTest):
    def test_a_delivery_in_a_later_phase_counts_for_the_phase_that_recorded_the_point(self):
        log = Log()
        log.add(T0 - 10, "watch", "session", event="phase", phase=1)
        times = [T0 + 10, T0 + 30]
        log.outing("o1", T0, times, deliver=False)
        log.add(T0 + 100, "watch", "session", event="phase", phase=2)
        log.deliver(T0 + 110, times)
        log.write(self.dir)
        sections = phase_sections(run(["summary", self.dir])[1])
        self.assertIn("Q6: 0 transfers, 0 woke a not-running app; 2 of 2 kept points delivered exactly once",
                      sections["1"])
        self.assertIn("Q6: 1 transfers, 1 woke a not-running app; 0 of 0 kept points", sections["2"])


class HubCursorTests(unittest.TestCase):
    def read(self, days):
        """`hub_watch_counts` against canned pages: `days` maps a date to its cursors, one per page."""
        requests = []

        class Connection:
            def request(self, method, path, headers):
                requests.append(path)
                self.date = path.split("/")[-1].split("?")[0]

            def getresponse(self):
                page = sum(r.split("/")[-1].split("?")[0] == self.date for r in requests) - 1
                if page >= len(days[self.date]):
                    raise AssertionError("the reader asked for a page past the end of the chain")
                body = json.dumps({"points": [{"source": "watch", "timestamp": iso(T0)}],
                                   "cursor": days[self.date][page]}).encode()
                return mock.Mock(status=200, read=lambda: body)

            def close(self):
                pass

        with mock.patch.object(report, "hub_connection", lambda *_: Connection()):
            return report.hub_watch_counts("http://127.0.0.1", TOKEN, None, set(days)), requests

    def test_valid_chains_empty_days_and_a_cursor_reused_on_another_day(self):
        counts, requests = self.read({"2026-06-13": [None], "2026-06-14": ["a", "b", None],
                                      "2026-06-15": ["a", None]})
        self.assertEqual(counts[round(T0 * 1000)], 6)  # the same timestamp on distinct pages counts each time
        self.assertEqual(len(requests), 6)

    def test_repeated_cursors_and_bad_types_are_unusable_input(self):
        for name, cursors, message in (("repeat", ["a", "a"], "repeated a page cursor"),
                                       ("cycle", ["a", "b", "a"], "repeated a page cursor"),
                                       *((repr(bad), [bad], "unreadable page")
                                         for bad in (True, False, 0, 5, 1.5, "", ["a"], {"a": 1}, "\ud800"))):
            with self.subTest(name), self.assertRaisesRegex(report.InputError, message):
                self.read({"2026-06-14": cursors})


GOOD_REPORT = """# M01 watch handover report

build: 7
commit: abc1234

""" + "\n".join(f"## Q{n}\n\nmeasured: value {n}\n" for n in range(1, 10)) + """
## Bars

- bar 300 m: pass
- bar 150 m: fail
"""


class SummaryOutingAgreementTests(LogDirTest):
    def test_q2_first_point_starts_at_tracking_start_like_the_outing_check(self):
        log = Log()
        log.add(T0 - 50, "watch", "session", event="phase", phase=2, mechanism="A")
        log.add(T0, "watch", "session", event="outing_start", outing="o1", mechanism="A",
                phone_lat=PHONE[0], phone_lon=PHONE[1])
        log.fix(T0 + 0.2, north(PHONE, 900))
        log.add(T0 + 0.5, "watch", "session", event="tracking_start", trigger="auto", touches=0)
        log.fix(T0 + 10, north(PHONE, 120))
        log.fix(T0 + 30, north(PHONE, 220))
        log.add(T0 + 31, "watch", "session", event="outing_end", outing="o1")
        log.deliver(T0 + 32, [T0 + 10, T0 + 30])
        log.write(self.dir)
        code, out = run(["summary", self.dir])
        self.assertEqual(code, 0, out)
        self.assertIn("worst first point 120.0 m, bar 300 m: pass", out)
        code, out = run(["outing", "--logs", self.dir])
        self.assertEqual(code, 0, out)
        self.assertIn("first point 120.0 m", out)


class CheckTests(unittest.TestCase):
    def check(self, text):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory, "M01-watch-handover.md")
            path.write_text(text, encoding="utf-8")
            return run(["check", str(path)])

    def test_complete_report_passes(self):
        code, out = self.check(GOOD_REPORT)
        self.assertEqual(code, 0, out)

    def test_missing_build_or_commit_fails(self):
        code, out = self.check(GOOD_REPORT.replace("build: 7\n", ""))
        self.assertEqual(code, 1)
        self.assertIn("build: line missing", out)
        code, out = self.check(GOOD_REPORT.replace("commit: abc1234\n", "commit:\n"))
        self.assertEqual(code, 1)
        self.assertIn("commit: line missing", out)

    def test_placeholder_build_or_commit_fails(self):
        for build in ("TBD", "-", "?", "`n/a`", "unknown"):
            with self.subTest(build=build):
                code, out = self.check(GOOD_REPORT.replace("build: 7\n", f"build: {build}\n"))
                self.assertEqual(code, 1, out)
                self.assertIn("build: line missing, empty or a placeholder", out)
        code, out = self.check(GOOD_REPORT.replace("commit: abc1234\n", "commit: TBD\n"))
        self.assertEqual(code, 1)
        self.assertIn("commit: line missing, a placeholder or not a commit hash", out)

    def test_question_without_measured_value_fails(self):
        code, out = self.check(GOOD_REPORT.replace("measured: value 3", "measured: TBD")
                               .replace("## Q5\n\nmeasured: value 5\n", ""))
        self.assertEqual(code, 1)
        self.assertIn("Q3: no measured value", out)
        self.assertIn("Q5: no section", out)

    def test_bar_without_pass_or_fail_fails(self):
        code, out = self.check(GOOD_REPORT.replace("bar 150 m: fail", "bar 150 m: unclear")
                               .replace("- bar 300 m: pass\n", ""))
        self.assertEqual(code, 1)
        self.assertIn("bar 300 m: no pass or fail", out)
        self.assertIn("bar 150 m: no pass or fail", out)

    def test_missing_report_is_unusable_input(self):
        code, out = run(["check", "/nonexistent/report.md"])
        self.assertEqual(code, 2)


if __name__ == "__main__":
    unittest.main()
