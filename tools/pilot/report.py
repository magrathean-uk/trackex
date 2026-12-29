#!/usr/bin/env python3
"""Pilot report tool for M01 (watch handover). The log vocabulary is in tools/pilot/README.md.

    report.py summary <logs>...              measured value of Q1 to Q9 per protocol phase
    report.py check <report.md>              the pilot report names build and commit, every
                                             question has a measured value, both bars pass or fail
    report.py outing --logs <dir> [--hub]    every phone-less outing meets the takeover rules (--hub: delivery
                                             read from the hub database, read-only over ssh)
    report.py zone-sleep --logs <dir>        every zone stay sleeps GPS and recovers near the edge
    report.py candidate --logs <dir>         aggregate candidate evidence with field observations

Exit status: 0 pass, 1 a rule failed, 2 unusable input. An absent value always fails.
"""

import argparse
import bisect
import datetime as dt
import hashlib
import http.client
import importlib.util
import ipaddress
import itertools
import json
import math
import os
import re
import socket
import ssl
import subprocess
import sys
import urllib.parse
from collections import Counter
from pathlib import Path

sys.dont_write_bytecode = True  # a tool run must not leave __pycache__ in the checkout


def _sibling(name):
    """A module next to this file, loaded by its path: found whatever sys.path holds (`python3 -I` has no script directory)."""
    existing = sys.modules.get(name)
    if existing is not None:
        return existing
    spec = importlib.util.spec_from_file_location(name, Path(__file__).resolve().with_name(name + ".py"))
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


hubdb = _sibling("hubdb")

EARTH_RADIUS_M = 6371008.8  # Contract.earthRadiusMetres
FIRST_POINT_BAR_M = 300.0
ZONE_EXIT_BAR_M = 150.0
MOVING_SPEED_MPS = 1.0
MAX_MOVING_GAP_S = 60.0
NEAR_ANSWER_AFTER_END_S = 60.0
# The presence answer's far distance (PresenceAnswer.farMetres): a false start needs the two fixes within it.
NEAR_PROOF_M = 150.0
# Both fixes behind that distance must be at most this old when the answer arrived, or it describes earlier positions.
NEAR_PROOF_AGE_S = 60.0
KINDS = {"session", "fix", "transfer", "heartbeat", "launch", "wake", "zone", "alert", "rearm", "import"}
REQUIRED_TOUCHES = {"A": 0, "B": 1}
PLACEHOLDERS = {"", "-", "?", "...", "tbd", "todo", "n/a", "na", "none", "no data", "pending", "unknown"}


class InputError(Exception):
    """The input cannot be judged (exit 2)."""


class Event:
    __slots__ = ("t", "device", "build", "commit", "kind", "fields", "where")

    def __init__(self, t, device, build, commit, kind, fields, where):
        self.t, self.device, self.build, self.commit = t, device, build, commit
        self.kind, self.fields, self.where = kind, fields, where

    def f(self, key, default=None):
        return self.fields.get(key, default)


# Parsing


def parse_time(text):
    if not isinstance(text, str):
        raise ValueError("t is not a string")
    value = dt.datetime.fromisoformat(text.replace("Z", "+00:00"))
    if value.tzinfo is None:
        raise ValueError("t has no offset")
    return value.timestamp()


def log_files(paths):
    files = []
    for raw in paths:
        path = Path(raw)
        if path.is_dir():
            files += sorted(p for p in path.rglob("*") if p.is_file() and p.suffix in (".jsonl", ".log"))
        elif path.is_file():
            files.append(path)
        else:
            raise InputError(f"{raw}: no such file or directory")
    if not files:
        raise InputError("no log files (*.jsonl, *.log) found in " + ", ".join(map(str, paths)))
    return files


def is_location(key):
    """Whether an export strips this field (the same keys as `LogStripping.isLocation`)."""
    lower = key.lower()
    return (lower in ("lat", "lon", "latitude", "longitude", "radius_m", "distance_m")
            or lower.endswith(("_lat", "_lon", "_latitude", "_longitude", "radius_m")) or lower.startswith("zone_"))


def canonical(value):
    """A parsed JSON value as comparable text: key order and `5` against `5.0` do not matter, `true` against `1` does."""
    def plain(item):
        if isinstance(item, dict):
            return {k: plain(v) for k, v in item.items()}
        if isinstance(item, list):
            return [plain(v) for v in item]
        return int(item) if isinstance(item, float) and item.is_integer() else item

    return json.dumps(plain(value), sort_keys=True)


def load_events(paths):
    """Every event of the logs, oldest first. An event already read from another file counts once, so a watch log
    pulled from the watch, the copy the phone received (Pilot/watch-logs) and an export of either do not double it.
    Lines are compared as parsed values, and a line whose location fields an export stripped matches the full line,
    which is the one kept. Repeats within one file stay: an event counts as often as the file holding it most often."""
    order = itertools.count()
    slots = {}  # event without location fields -> where its occurrences sit among the events of the same time
    groups = {}  # event without location fields -> {location fields: [(order, event)]}
    for path in log_files(paths):
        here, positions = {}, {}
        with open(path, encoding="utf-8") as handle:
            for number, line in enumerate(handle, 1):
                if not line.strip():
                    continue
                where = f"{path.name}:{number}"
                try:
                    obj = json.loads(line)
                    if set(obj) != {"t", "device", "build", "commit", "kind", "fields"}:
                        raise ValueError("keys are not {t, device, build, commit, kind, fields}")
                    if obj["kind"] not in KINDS:
                        raise ValueError(f"unknown kind {obj['kind']!r}")
                    if obj["device"] not in ("phone", "watch") or not isinstance(obj["fields"], dict):
                        raise ValueError("bad device or fields")
                    event = Event(parse_time(obj["t"]), obj["device"], obj["build"], obj["commit"],
                                  obj["kind"], obj["fields"], where)
                except (ValueError, TypeError, KeyError) as error:
                    raise InputError(f"{where}: not a diagnostics line ({error})") from error
                shared = {k: v for k, v in event.fields.items() if not is_location(k)}
                key = canonical([event.t, event.device, event.build, event.commit, event.kind, shared])
                located = frozenset((k, canonical(v)) for k, v in event.fields.items() if is_location(k))
                position = next(order)
                positions.setdefault(key, []).append(position)
                here.setdefault((key, located), []).append((position, event))
        for key, found in positions.items():
            known = slots.setdefault(key, [])
            known.extend(found[len(known):])
        for (key, located), found in here.items():
            known = groups.setdefault(key, {}).setdefault(located, [])
            known.extend(found[len(known):])
    merged = []
    for key, variants in groups.items():
        kept = []  # (location fields, position, event)
        # Fullest first: a line with fewer location fields is the same event as a kept line that holds all of them.
        for located in sorted(variants, key=len, reverse=True):
            covered = sum(located <= other for other, _, _ in kept)
            kept += [(located, position, event) for position, event in variants[located][covered:]]
        kept.sort(key=lambda item: item[1])
        for i, (_, position, event) in enumerate(kept):
            merged.append((event.t, slots[key][i] if i < len(slots[key]) else position, event))
    if not merged:
        raise InputError("the logs hold no diagnostics line")
    merged.sort(key=lambda item: item[:2])
    return [event for _, _, event in merged]


# Geometry and helpers


def distance_m(lat1, lon1, lat2, lon2):
    p1, p2 = math.radians(lat1), math.radians(lat2)
    h = math.sin((p2 - p1) / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(math.radians(lon2 - lon1) / 2) ** 2
    return 2 * EARTH_RADIUS_M * math.asin(min(1.0, math.sqrt(h)))


def number(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def coords(fields, lat_key="lat", lon_key="lon"):
    lat, lon = number(fields.get(lat_key)), number(fields.get(lon_key))
    return None if lat is None or lon is None else (lat, lon)


def session(events, name):
    return [e for e in events if e.kind == "session" and e.f("event") == name]


def fix_summaries(events, device="watch"):
    """The `fix_summary` session lines (one a minute, no position) that replace per-fix lines in new logs."""
    return [e for e in session(events, "fix_summary") if e.device == device]


def count(e, key):
    """A summary count; an absent or malformed one is 0."""
    value = number(e.f(key))
    return int(value) if value is not None and value >= 0 else 0


def recorded_total(e, key):
    """A whole-number total as the app logged it, a zero included; None when it is absent or malformed, so a receipt
    cannot show a value nobody measured (unlike `count`)."""
    value = e.f(key)
    return value if type(value) is int and value >= 0 else None


def kept_points(events, device="watch"):
    """Kept points from `fix` lines, one per timestamp (ms), in time order."""
    points = {}
    for e in events:
        if e.kind == "fix" and e.device == device and e.f("kept") is True:
            ts = number(e.f("ts"))
            if ts is not None:
                points.setdefault(int(ts), e)
    return [points[k] for k in sorted(points)]


def delivered_counts(events):
    counts = Counter()
    for e in events:
        if e.kind == "transfer" and e.device == "phone" and e.f("direction") == "received" and e.f("committed") is True:
            for item in str(e.f("timestamps", "")).split(","):
                if item.strip():
                    try:
                        counts[int(item)] += 1
                    except ValueError as error:
                        raise InputError(f"{e.where}: timestamps holds {item.strip()!r}, not epoch ms") from error
    return counts


def presence_replies(events):
    """What became of the presence pings the phone received, or None without one. Receiving a ping proves no answer:
    only `answered: true` does (the answer message was queued). A line without that field, as older builds wrote it,
    is counted as unknown."""
    pings = [e for e in events if e.kind == "heartbeat" and e.device == "phone" and e.f("direction") == "presence_ping"]
    if not pings:
        return None
    woke = sum(e.f("app_state") == "not_running" for e in pings)
    answered = sum(e.f("answered") is True for e in pings)
    failed = sum(e.f("answered") is False for e in pings)
    return (f"{len(pings)} presence pings received, {woke} woke a not-running app; answers: {answered} queued, "
            f"{failed} failed, {len(pings) - answered - failed} unknown")


def fmt_m(value):
    return f"{value:.1f} m"


def offset_s(ts_ms, origin):
    return f"+{ts_ms / 1000 - origin:.0f} s"


# Outings


def present(value):
    return value is not None and not (isinstance(value, str) and value.strip().lower() in PLACEHOLDERS)


def outings(events):
    """(name, start, end) per outing; end is the first outing_end with the same id after the start, if any.
    A start without an outing id has no end and is named after its log line."""
    ends = session(events, "outing_end")
    found = []
    for start in session(events, "outing_start"):
        oid = start.f("outing")
        if not present(oid):
            found.append((start.where, start, None))
            continue
        end = next((e for e in ends if e.f("outing") == oid and e.t >= start.t), None)
        found.append((oid, start, end))
    return found


def in_window(events, start, end):
    return [e for e in events if start.t <= e.t and (end is None or e.t <= end.t)]


def edge_distance(point, fields, prefix):
    centre = coords(fields, f"{prefix}lat", f"{prefix}lon")
    radius = number(fields.get(f"{prefix}radius_m"))
    if centre is None or radius is None:
        return None
    return max(0.0, distance_m(point[0], point[1], *centre) - radius)


def logged_edge(fields):
    """The distance to the nearest zone edge a fix line carries (builds from round 2 on), at least 0."""
    edge = number(fields.get("zone_edge_m"))
    return None if edge is None else max(0.0, edge)


def first_point_distance(start, first):
    """Distance from the first point to where the phone was left, or to that zone's edge."""
    if number(start.f("zone_radius_m")) is not None and logged_edge(first.fields) is not None:
        return logged_edge(first.fields)
    point = coords(first.fields)
    if point is None:
        return None
    if number(start.f("zone_radius_m")) is not None:
        return edge_distance(point, start.fields, "zone_")
    phone = coords(start.fields, "phone_lat", "phone_lon")
    return None if phone is None else distance_m(point[0], point[1], *phone)


def outing_points(start, end, events):
    """Kept watch points of an outing: inside its window and from its first tracking_start on."""
    window = in_window(events, start, end)
    tracking = session(window, "tracking_start")
    since = tracking[0].t if tracking else start.t
    return [p for p in kept_points(window) if p.t >= since]


def false_start(start, end, events):
    """The verdict distance (m) when an outing was a false start, else False.

    A false start is not a phone-less outing: the watch went to zone sleep at its start and never to `full` (and
    kept no point) before it ended, and the phone answered the ping that started it with a `near` verdict before
    the end or within `NEAR_ANSWER_AFTER_END_S` after it (the phone's heartbeat ends the outing a moment before
    its answer arrives). The answer must prove proximity: `proximity_proven`, or in older logs a `distance_m` (both
    sides had a fix) of at most `NEAR_PROOF_M`, from fixes both at most `NEAR_PROOF_AGE_S` old at the answer (`phone_fix_age_s`,
    `watch_fix_age_s`). A `near` without fixes is only the fallback verdict and proves nothing. Nothing was recorded,
    so the outing rules have nothing to judge."""
    if end is None:
        return False
    states = [e for e in session(events, "state") if e.device == "watch" and e.t <= end.t]
    # The state line that started the outing is written just before its outing_start line.
    before = [e for e in states if e.t <= start.t]
    if not before or before[-1].f("to") != "zone-sleep" or any(e.f("to") == "full" for e in states if e.t > start.t):
        return False
    if outing_points(start, end, events):
        return False
    pings = [e for e in session(events, "presence_ping") if e.device == "watch" and e.t <= start.t]
    if not pings or not present(pings[-1].f("id")):
        return False
    ping = pings[-1]
    for answer in session(events, "presence_answer"):
        distance = number(answer.f("distance_m"))
        # From round 4 `proximity_proven` is the policy's own proof; round 3 set it from the distance alone and older
        # logs carry the distance, so the fix ages are checked here for every log.
        proven = answer.f("proximity_proven") is True or (distance is not None and distance <= NEAR_PROOF_M)
        if (answer.device == "watch" and answer.f("id") == ping.f("id") and answer.f("verdict") == "near"
                and ping.t <= answer.t <= end.t + NEAR_ANSWER_AFTER_END_S and proven and fresh_fixes(answer)):
            return distance if distance is not None else "proven"
    return False


def fresh_fixes(answer):
    """Whether both fixes behind a presence answer's distance were 0 to `NEAR_PROOF_AGE_S` old at the answer (a
    negative age is a fix from the future and proves nothing)."""
    ages = [number(answer.f(key)) for key in ("phone_fix_age_s", "watch_fix_age_s")]
    return all(age is not None and 0 <= age <= NEAR_PROOF_AGE_S for age in ages)


def split_false_starts(found, events):
    """`outings` split into those to judge and the proven false starts as (name, verdict distance), for both the
    outing check and the summary's 300 m bar."""
    judged, false = [], []
    for name, start, end in found:
        near = false_start(start, end, events)
        if near is False:
            judged.append((name, start, end))
        else:
            false.append((name, near))
    return judged, false


def check_outing(name, start, end, events, delivered):
    """Returns (failures, facts) for one outing; each failure names the missed rule."""
    failures, facts = [], {}
    if not present(start.f("outing")):
        failures.append("outing id: outing_start has no outing id, so its end cannot be paired")
    mechanism = start.f("mechanism")
    if mechanism not in REQUIRED_TOUCHES:
        return failures + [f"mechanism: {mechanism!r} is not A or B"], facts
    if end is None:
        failures.append("outing end: no outing_end line")
    window = in_window(events, start, end)
    tracking = session(window, "tracking_start")
    touches = number(tracking[0].f("touches")) if tracking else None
    facts["touches"] = touches
    if touches is None:
        failures.append("touch count: no tracking_start with touches")
    elif touches != REQUIRED_TOUCHES[mechanism]:
        failures.append(f"touch count: {touches} touches, mechanism {mechanism} needs {REQUIRED_TOUCHES[mechanism]}")
    points = outing_points(start, end, events)
    if not points:
        failures.append("kept points: no kept watch point")
        return failures, facts
    origin = number(points[0].f("ts")) / 1000
    if mechanism == "A":
        distance = first_point_distance(start, points[0])
        facts["first_point_m"] = distance
        if distance is None:
            # Logs from round 3 on carry no position at all (and exports strip older ones): not measured.
            facts.setdefault("unmeasured", []).append("first point")
        elif distance > FIRST_POINT_BAR_M:
            failures.append(f"first point: {fmt_m(distance)} from the phone, over {FIRST_POINT_BAR_M:.0f} m")
    gaps = []
    for prev, cur in zip(points, points[1:]):
        moving = all((number(p.f("speed")) or -1) > MOVING_SPEED_MPS for p in (prev, cur))
        gap = (number(cur.f("ts")) - number(prev.f("ts"))) / 1000
        if moving and gap > MAX_MOVING_GAP_S:
            gaps.append(f"{gap:.0f} s after {offset_s(number(prev.f('ts')), origin)}")
    facts["gaps"] = len(gaps)
    if gaps:
        failures.append(f"moving gap: {', '.join(gaps)} (over {MAX_MOVING_GAP_S:.0f} s)")
    target = "hub" if delivered.get("hub") else "phone"
    counts = delivered["counts"]
    lost = [offset_s(int(number(p.f("ts"))), origin) for p in points if counts.get(int(number(p.f("ts"))), 0) == 0]
    doubled = [offset_s(int(number(p.f("ts"))), origin) for p in points if counts.get(int(number(p.f("ts"))), 0) > 1]
    facts["kept"], facts["lost"], facts["duplicated"] = len(points), len(lost), len(doubled)
    if lost:
        failures.append(f"exactly once: {len(lost)} kept point(s) never reached the {target} ({', '.join(lost)})")
    if doubled:
        failures.append(f"exactly once: {len(doubled)} kept point(s) reached the {target} twice or more "
                        f"({', '.join(doubled)})")
    return failures, facts


# Zone stays


class Stay:
    """One stay of the watch in a zone. `since` is the previous watch zone line (fixes at or before it belong to
    an earlier stay), `until` is this stay's exit or, without one, the next enter line. `next_enter` is the time of
    the enter line after this stay's exit: recovery is looked for only before it."""
    __slots__ = ("name", "enter", "exit", "since", "until", "next_enter")

    def __init__(self, name, enter, exit_, since, until):
        self.name, self.enter, self.exit, self.since, self.until = name, enter, exit_, since, until
        self.next_enter = math.inf


def zone_stays(events):
    """Every stay of the watch in a zone, in time order; exit is None when it never left."""
    lines = [e for e in events if e.kind == "zone" and e.device == "watch" and e.f("transition") in ("enter", "exit")]
    stays, open_enter, previous, count = [], None, -math.inf, 0
    for e in lines:
        if e.f("transition") == "enter":
            if open_enter is not None:
                stays.append(Stay(f"stay {count}", open_enter, None, previous, e.t))
                previous = open_enter.t
            elif stays and stays[-1].next_enter == math.inf:
                stays[-1].next_enter = e.t
            count += 1
            open_enter = e
        elif open_enter is not None:
            stays.append(Stay(f"stay {count}", open_enter, e, previous, e.t))
            previous, open_enter = e.t, None
        else:
            previous = e.t
    if open_enter is not None:
        stays.append(Stay(f"stay {count}", open_enter, None, previous, math.inf))
    return stays


def producer(e):
    """The build that wrote a line."""
    return e.build, e.commit


class ZoneEvidence:
    """The lists every stay is judged from, built once per command run."""

    def __init__(self, events):
        self.events = events
        self.summaries = fix_summaries(events)
        # A build that wrote any fix_summary line is judged from them, before its first one too.
        self.summarised = {producer(e) for e in self.summaries}
        self.points = sorted(kept_points(events), key=lambda p: p.t)
        self.point_times = [p.t for p in self.points]
        self.watch = sorted((e for e in events if e.device == "watch"), key=lambda e: e.t)
        self.watch_times = [e.t for e in self.watch]

    def builds_of(self, stay):
        """The builds that produced the watch lines of a stay."""
        first = bisect.bisect_left(self.watch_times, stay.enter.t)
        last = bisect.bisect_left(self.watch_times, stay.until)
        lines = self.watch[first:last] + [stay.enter] + ([stay.exit] if stay.exit is not None else [])
        return {producer(e) for e in lines}

    def first_point_after_exit(self, stay):
        """The first kept point from the exit (one logged at the exit time included) to the next zone entry."""
        first = bisect.bisect_left(self.point_times, stay.exit.t)
        last = max(bisect.bisect_left(self.point_times, stay.next_enter),
                   bisect.bisect_right(self.point_times, stay.exit.t))
        return min(self.points[first:last], key=lambda p: number(p.f("ts")), default=None)


def check_stay(stay, evidence):
    failures, facts = [], {}
    enter, exit_ = stay.enter, stay.exit
    centre = coords(enter.fields)
    radius = number(enter.f("radius_m"))
    # What each build of the stay logged decides its evidence: fix_summary counts, or a fix line per fix from a
    # build that writes none. A stay spanning both is judged from both.
    builds = evidence.builds_of(stay)
    summarising = builds & evidence.summarised
    extra_counts, complete = [], True
    if summarising:
        # New logs write raw lines only for kept points; `full_in_zone` already leaves out the placing fix.
        covering = [e for e in evidence.summaries
                    if producer(e) in summarising and e.t >= enter.t and e.t > stay.since
                    and e.t - (number(e.f("window_s")) or 0) <= stay.until]
        counts = [e.f("full_in_zone") for e in covering]
        if not covering:
            complete = False
            failures.append("GPS sleep: no fix_summary line covers the stay")
        elif any(type(value) is not int or value < 0 for value in counts):
            complete = False
            failures.append("GPS sleep: missing or invalid full_in_zone on a covering fix_summary line")
        else:
            extra_counts.append(sum(counts))
            if extra_counts[-1]:
                failures.append(f"GPS sleep: {extra_counts[-1]} full-accuracy fix(es) inside the zone after the one "
                                f"that placed the watch inside (from fix_summary lines)")
    # Logs from round 3 on carry no zone geometry; without fix_summary lines the stay needs it.
    if builds - evidence.summarised:
        if centre is None or radius is None:
            complete = False
            facts.setdefault("unmeasured", []).append("GPS sleep")
        else:
            inside = [e for e in evidence.events
                      if e.kind == "fix" and e.device == "watch" and e.f("full_accuracy") is True
                      and producer(e) not in evidence.summarised and stay.since < e.t <= stay.until
                      and coords(e.fields) is not None and distance_m(*coords(e.fields), *centre) <= radius]
            if producer(enter) in evidence.summarised:
                # The summarising build placed the watch inside, so every later fix line is an extra one.
                placing_t = enter.t
            else:
                placing = [e for e in inside if e.t <= enter.t] or [e for e in inside if e.t > enter.t][:1]
                placing_t = placing[-1].t if placing else enter.t
            extra = [e for e in inside if e.t > placing_t]
            extra_counts.append(len(extra))
            if extra:
                failures.append(f"GPS sleep: {len(extra)} full-accuracy fix(es) inside the zone after the one that "
                                f"placed the watch inside (first {extra[0].t - enter.t:.0f} s after entering)")
    if complete:
        facts["extra_fixes"] = sum(extra_counts)
    if exit_ is None:
        failures.append("recovery: no zone exit line")
        return failures, facts
    after = evidence.first_point_after_exit(stay)
    if after is None:
        failures.append("recovery: no kept point after leaving")
        return failures, facts
    point = coords(after.fields)
    distance = logged_edge(after.fields)
    if distance is None and point is not None and centre is not None and radius is not None:
        distance = edge_distance(point, enter.fields, "")
    facts["exit_edge_m"] = distance
    if distance is None:
        facts.setdefault("unmeasured", []).append("recovery")
    elif distance > ZONE_EXIT_BAR_M:
        failures.append(f"recovery: first point after leaving {fmt_m(distance)} from the zone edge, "
                        f"over {ZONE_EXIT_BAR_M:.0f} m")
    return failures, facts


# Hub (read-only)


def hub_token(ref):
    command = os.environ.get("TRACKEX_OP_CACHED", "op-cached")
    try:
        result = subprocess.run([command, ref], capture_output=True, text=True, timeout=120, check=False)
    except OSError as error:
        raise InputError(f"hub token: cannot run {command} ({error.strerror})") from error
    token = result.stdout.strip()
    if result.returncode != 0 or not token:
        raise InputError(f"hub token: {command} returned no value for {ref}")
    return token


class PinnedConnection(http.client.HTTPSConnection):
    def __init__(self, host, port, fingerprint):
        context = ssl.create_default_context()
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
        super().__init__(host, port, context=context, timeout=30)
        self.fingerprint = fingerprint

    def connect(self):
        super().connect()
        seen = hashlib.sha256(self.sock.getpeercert(binary_form=True)).hexdigest()
        if seen != self.fingerprint:
            self.close()
            raise InputError("hub: certificate fingerprint does not match the pinned one")


def hub_connection(url, fingerprint):
    parts = urllib.parse.urlsplit(url)
    if parts.scheme == "https":
        if not fingerprint:
            raise InputError("hub: an https hub needs --fingerprint (SHA-256 of its certificate)")
        return PinnedConnection(parts.hostname, parts.port or 443, fingerprint.replace(":", "").lower())
    if parts.scheme == "http":
        try:
            loopback = ipaddress.ip_address(socket.gethostbyname(parts.hostname or "")).is_loopback
        except (OSError, ValueError):
            loopback = False
        if not loopback:
            raise InputError("hub: plain http is allowed only on the loopback address")
        return http.client.HTTPConnection(parts.hostname, parts.port or 80, timeout=30)
    raise InputError(f"hub: unsupported URL {url!r}")


def hub_watch_counts(url, token, fingerprint, dates):
    """Counts the hub's watch points per timestamp (ms) over the given days (GET /v1/days/{date})."""
    counts = Counter()
    base = urllib.parse.urlsplit(url).path.rstrip("/")
    for date in sorted(dates):
        cursor, seen = None, set()
        while True:
            path = f"{base}/v1/days/{date}" + (f"?cursor={urllib.parse.quote(cursor, safe='')}" if cursor else "")
            connection = hub_connection(url, fingerprint)
            try:
                connection.request("GET", path, headers={"Authorization": f"Bearer {token}",
                                                         "Accept": "application/json"})
                reply = connection.getresponse()
                body = reply.read()
            except OSError as error:
                raise InputError(f"hub: GET /v1/days/{date} failed ({error})") from error
            finally:
                connection.close()
            if reply.status != 200:
                raise InputError(f"hub: GET /v1/days/{date} replied {reply.status}")
            try:
                page = json.loads(body)
                for point in page["points"]:
                    if point.get("source") == "watch":
                        counts[round(parse_time(point["timestamp"]) * 1000)] += 1
                cursor = page.get("cursor")
                if cursor is not None:
                    # The contract: a non-empty string, or null on the last page.
                    if not isinstance(cursor, str) or not cursor:
                        raise ValueError("cursor is not a non-empty string or null")
                    cursor.encode("utf-8")
            except (ValueError, TypeError, KeyError, AttributeError) as error:
                raise InputError(f"hub: GET /v1/days/{date} returned an unreadable page ({error!r})") from error
            if cursor is None:
                break
            if cursor in seen:
                raise InputError(f"hub: GET /v1/days/{date} repeated a page cursor")
            seen.add(cursor)
    return counts


def days_around(points):
    """The UTC day of every point and the day on either side, since the hub's local day can differ by one."""
    dates = set()
    expanded = None  # consecutive fixes mostly share a day, so its dates are built once
    for p in points:
        day = dt.datetime.fromtimestamp(number(p.f("ts")) / 1000, dt.timezone.utc).date()
        if day == expanded:
            continue
        expanded = day
        dates.update(str(day + dt.timedelta(days=k)) for k in (-1, 0, 1))
    return dates


def hub_watch_counts_db(dates, db=None):
    """Counts the hub's watch points per timestamp (ms) over the given days from the read-only database."""
    days = sorted(dates)
    if not all(re.fullmatch(r"\d{4}-\d{2}-\d{2}", d) for d in days):
        raise InputError("hub: malformed day")
    listed = ",".join(f"'{d}'" for d in days)
    try:
        found = hubdb.rows(f"SELECT ts_ms, count(*) FROM points WHERE source = 'watch' AND day IN ({listed}) "
                           f"GROUP BY ts_ms;", db)
        return Counter({int(ts): int(n) for ts, n in found})
    except (hubdb.HubDBError, ValueError, TypeError) as error:
        raise InputError(f"hub: {error}") from error


# Commands


def since_filter(events, since):
    """Keep events at or after `since` (ISO 8601 with offset), so a day's check ignores older outings."""
    if not since:
        return events
    try:
        cut = parse_time(since)
    except ValueError as error:
        raise InputError(f"--since: {error}") from error
    kept = [e for e in events if e.t >= cut]
    if not kept:
        raise InputError("the logs hold no diagnostics line after --since")
    return kept


def unmeasured(facts):
    """The checks a log without positions could not measure, for a PASS line."""
    names = facts.get("unmeasured")
    return f"; unmeasured (no positions in the log): {', '.join(names)}" if names else ""


def cmd_outing(args):
    events = since_filter(load_events([args.logs]), args.since)
    found = outings(events)
    if not found:
        print("FAIL no phone-less outing in the logs")
        return 1
    if args.hub_db and args.hub_api:
        raise InputError("hub: --hub-db and --hub-api exclude each other")
    if args.hub or args.hub_api or args.hub_db:
        all_points = [p for _, s, e in found for p in outing_points(s, e, events)]
        if args.hub_api:
            url = args.hub_url or os.environ.get("TRACKEX_HUB_URL")
            if not url:
                raise InputError("hub: --hub-api needs --hub-url or TRACKEX_HUB_URL")
            if not args.token_ref:
                raise InputError("hub: --hub-api needs --token-ref or TRACKEX_HUB_TOKEN_REF")
            counts = hub_watch_counts(url, hub_token(args.token_ref), args.fingerprint, days_around(all_points))
        else:
            counts = hub_watch_counts_db(days_around(all_points), args.hub_db)
        delivered = {"hub": True, "counts": counts}
    else:
        delivered = {"hub": False, "counts": delivered_counts(events)}
    failed = 0
    judged, false = split_false_starts(found, events)
    for name, near in false:
        where = f"within {NEAR_PROOF_M:.0f} m" if near == "proven" else f"{fmt_m(near)} away"
        print(f"FALSE START outing {name}: the phone answered near {where} and the watch stayed in zone "
              "sleep; not a phone-less outing, not judged")
    if not judged:
        print(f"FAIL no phone-less outing in the logs ({len(found)} false start(s))")
        return 1
    for name, start, end in judged:
        failures, facts = check_outing(name, start, end, events, delivered)
        if failures:
            failed += 1
            for failure in failures:
                print(f"FAIL outing {name}: {failure}")
        else:
            extra = f", first point {fmt_m(facts['first_point_m'])}" if facts.get("first_point_m") is not None else ""
            print(f"PASS outing {name}: {facts['touches']} touches, {facts['kept']} kept points{extra}{unmeasured(facts)}")
    starts = len(found) - len(judged)
    extra = f"; {starts} false start(s) not judged" if starts else ""
    print(f"{len(judged) - failed} of {len(judged)} outings pass{extra}")
    return 1 if failed else 0


def cmd_zone_sleep(args):
    events = since_filter(load_events([args.logs]), args.since)
    stays = zone_stays(events)
    if not stays:
        print("FAIL no zone stay in the logs")
        return 1
    failed = 0
    evidence = ZoneEvidence(events)
    for stay in stays:
        name = stay.name
        failures, facts = check_stay(stay, evidence)
        if failures:
            failed += 1
            for failure in failures:
                print(f"FAIL {name}: {failure}")
        else:
            reach = f"first point after leaving {fmt_m(facts['exit_edge_m'])} from the edge" \
                if facts.get("exit_edge_m") is not None else "stay judged"
            print(f"PASS {name}: {reach}{unmeasured(facts)}")
    print(f"{len(stays) - failed} of {len(stays)} stays pass")
    return 1 if failed else 0


def phase_windows(events):
    markers = session(events, "phase")
    windows = []
    if not markers or events[0].t < markers[0].t:
        windows.append(("before any phase", None, events[0].t, markers[0].t if markers else math.inf))
    for i, marker in enumerate(markers):
        end = markers[i + 1].t if i + 1 < len(markers) else math.inf
        label = f"phase {marker.f('phase')}" + (f" (mechanism {marker.f('mechanism')})" if marker.f("mechanism") else "")
        windows.append((label, marker, marker.t, end))
    return windows


def measure(events, all_events, evidence):
    """Measured value of each question for one phase; 'no data' when nothing was logged."""
    watch = [e for e in events if e.device == "watch"]
    out = {}
    dormant_starts, dormant_ends = session(watch, "dormant_start"), session(watch, "dormant_end")
    if dormant_starts or dormant_ends:
        reasons = Counter(e.f("reason", "unknown") for e in dormant_ends)
        ended = ", ".join(f"{k} {v}" for k, v in sorted(reasons.items())) or "none ended"
        out[1] = f"{len(dormant_starts)} dormant sessions started; ended: {ended}"
    starts = session(watch, "tracking_start")
    auto = [e for e in starts if e.f("trigger") == "auto"]
    found = [(n, s, e) for n, s, e in outings(all_events) if s in events]
    firsts = []
    a_outings = [o for o in found if o[1].f("mechanism") == "A"]
    judged, false = split_false_starts(a_outings, all_events)
    for _, start, end in judged:
        pts = outing_points(start, end, all_events)
        # "missing": no kept point to measure, a failure; None: a point the log gives no position for.
        firsts.append(first_point_distance(start, pts[0]) if pts else "missing")
    pings = Counter(e.f("outcome", "unknown") for e in session(watch, "presence_end"))
    if starts or found or pings:
        text = f"{len(auto)} automatic tracking starts"
        if pings:
            text += "; presence waits: " + ", ".join(f"{k} {v}" for k, v in sorted(pings.items()))
        if firsts:
            measured = [d for d in firsts if d is not None and d != "missing"]
            unmeasured = sum(d is None for d in firsts)
            worst = fmt_m(max(measured)) if measured else "unmeasured"
            # As for zone recovery: fail on a measured breach or a missing first point, never on a distance a
            # stripped log cannot give (round 4 low 2).
            if "missing" in firsts or (measured and max(measured) > FIRST_POINT_BAR_M):
                bar = "fail"
            elif unmeasured:
                bar = f"unmeasured for {unmeasured} of {len(firsts)} outings"
            else:
                bar = "pass"
            text += f"; A outings {len(firsts)}, worst first point {worst}, bar 300 m: {bar}"
        if false:
            text += f"; {len(false)} false start(s) left out of the 300 m bar"
        out[2] = text
    refresh = [e for e in watch if e.kind == "wake" and e.f("task") == "refresh"]
    if refresh:
        out[3] = f"{sum(e.f('fix_obtained') is True for e in refresh)} of {len(refresh)} refresh tasks obtained a fix"
    presses = [e for e in starts if e.f("trigger") in ("action_button", "complication")]
    if presses:
        one = sum(number(e.f("touches")) == 1 for e in presses)
        out[4] = f"{one} of {len(presses)} button or complication starts took one press"
    fixes = Counter()
    summaries = fix_summaries(watch)
    if summaries:
        fixes.update({"gps": sum(count(e, "gps") for e in summaries), "phone": sum(count(e, "phone") for e in summaries)})
        fixes = Counter({k: v for k, v in fixes.items() if v})
    # The whole input says which builds write summaries, not this phase: the summary that counts a kept fix late in a
    # phase can be written in the next one.
    fixes.update(e.f("source", "unknown") for e in watch
                 if e.kind == "fix" and producer(e) not in evidence.summarised)
    if fixes:
        out[5] = "watch fixes by source: " + ", ".join(f"{k} {v}" for k, v in sorted(fixes.items()))
    received = [e for e in events if e.kind == "transfer" and e.device == "phone" and e.f("direction") == "received"]
    replies = presence_replies(events)
    transfers = None
    counts = delivered_counts(all_events)
    kept = [int(number(p.f("ts"))) for p in kept_points(events)]
    # A point belongs to the phase that recorded it, also when the phone received it in a later one.
    received_anywhere = any(e.kind == "transfer" and e.device == "phone" and e.f("direction") == "received"
                            for e in all_events)
    if received or (kept and received_anywhere):
        woke = sum(e.f("app_state") == "not_running" for e in received)
        once = sum(counts.get(ts, 0) == 1 for ts in kept)
        transfers = (f"{len(received)} transfers, {woke} woke a not-running app; {once} of {len(kept)} kept points "
                     f"delivered exactly once")
    if transfers or replies:
        out[6] = "; ".join(part for part in (transfers, replies) if part)
    restarts = [e for e in watch if e.kind == "launch" and e.f("after_restart") is True]
    rearm = Counter(e.f("event") for e in watch if e.kind == "rearm")
    if restarts or rearm:
        out[7] = (f"{len(restarts)} launches after restart; {rearm.get('notification_posted', 0)} notifications, "
                  f"{rearm.get('tapped', 0)} taps, {rearm.get('needs_rearm', 0)} restarts needing re-arm")
    stays = [s for s in zone_stays(all_events) if s.enter in events]
    if stays:
        results = [check_stay(s, evidence) for s in stays]
        counts = [f["extra_fixes"] for _, f in results if "extra_fixes" in f]
        extra = str(sum(counts)) if len(counts) == len(results) else "unknown number of"
        edges = [f.get("exit_edge_m") for _, f in results]
        measured = [d for d in edges if d is not None]
        worst = f"{fmt_m(max(measured))} from the edge" if measured else "unmeasured"
        # Fail only on a measured breach or a failed recovery check; a distance a stripped log cannot give is
        # reported as unmeasured (round 4 low 2).
        recovery_failed = any(m.startswith("recovery:") for fails, _ in results for m in fails)
        if recovery_failed or (measured and max(measured) > ZONE_EXIT_BAR_M):
            bar = "fail"
        elif len(measured) < len(edges):
            bar = f"unmeasured for {len(edges) - len(measured)} of {len(edges)} stays"
        else:
            bar = "pass"
        out[8] = (f"{len(stays)} stays, {extra} full-accuracy fixes inside after placement, worst first point "
                  f"after leaving {worst}, bar 150 m: {bar}")
    exits = session([e for e in events if e.device == "phone"], "exit_in_background")
    if exits:
        moved = []
        for ex in exits:
            launch = next((e for e in all_events if e.device == "phone" and e.kind == "launch" and e.t > ex.t), None)
            a, b = coords(ex.fields), coords(launch.fields) if launch else None
            if launch is None:
                moved.append("no relaunch")
            elif a and b:
                moved.append(fmt_m(distance_m(*a, *b)))
            else:  # the app writes no position any more, and an export strips the one in an older log
                moved.append("relaunched, distance not collected")
        out[9] = "moved before relaunch: " + ", ".join(moved)
    return out


def cmd_summary(args):
    events = load_events(args.logs)
    builds = sorted({(e.device, e.build, e.commit) for e in events})
    for device, build, commit in builds:
        print(f"{device}: build {build} commit {commit}")
    evidence = ZoneEvidence(events)
    for label, _, start, end in phase_windows(events):
        window = [e for e in events if start <= e.t < end]
        values = measure(window, events, evidence)
        print(f"\n{label}")
        for question in range(1, 10):
            print(f"  Q{question}: {values.get(question, 'no data')}")
    return 0


def cmd_candidate(args):
    events = load_events([args.logs])
    builds = {(e.build, e.commit) for e in events}
    if len(builds) != 1:
        raise InputError("candidate logs must name one build and commit")
    build, commit = next(iter(builds))
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+)*", str(build)) or not re.fullmatch(r"[0-9a-f]{7,40}", str(commit)):
        raise InputError("candidate build or commit has an unexpected format")
    account = []
    health = []
    for e in events:
        if e.kind == "transfer" and e.device == "phone" and e.f("direction") == "received" and e.f("committed") is True:
            account.append("Watch batch committed")
        if e.kind == "alert" and e.device == "phone" and e.f("watchdog") == "notification_presented":
            account.append("Foreground alert presented")
        if e.device != "phone" or e.f("feature") != "health-import":
            continue
        if e.kind == "import":
            seconds = e.f("seconds")
            if type(seconds) not in (float, int) or not math.isfinite(seconds) or seconds < 0:
                raise InputError("Health elapsed seconds are missing or invalid")
            health.append({"routes": recorded_total(e, "workouts"), "stored": recorded_total(e, "stored"),
                           "seconds": seconds})
            account.append("Health routes imported")
        if e.kind == "wake" and e.f("reason") == "protected-data-available":
            account.append("Health retried after protected data became available")
    facts = {"outstanding_batches": args.outstanding_batches, "alert": args.alert, "map": args.map,
             "health_progress": args.health_progress, "foreground_response": args.foreground_response}
    missing = [name for name, value in facts.items() if value is None]
    missing.extend(sorted({"phone", "watch"} - {e.device for e in events}))
    if not health or any(run["routes"] is None or run["stored"] is None for run in health):
        missing.append("health import totals")
    print(json.dumps({"build": build, "commit": commit, "mode": args.mode, "receipt": "incomplete" if missing else "recorded",
                      "event_order": account, "health_runs": health, "observed": facts, "missing": missing}, indent=2))
    return 1 if missing else 0


def nonnegative_int(value):
    if not value.isdecimal():
        raise argparse.ArgumentTypeError("expected a non-negative whole number")
    return int(value)


def clean(value):
    return value.strip().strip("`*_").strip()


def cmd_check(args):
    path = Path(args.report)
    if not path.is_file():
        raise InputError(f"{path}: no such file")
    lines = path.read_text(encoding="utf-8").splitlines()
    problems = []

    def field(name, pattern):
        for line in lines:
            match = re.match(rf"^\s*(?:[-*]\s*)?{name}:\s*(.*)$", line, re.IGNORECASE)
            if match:
                value = clean(match.group(1))
                if value.lower() in PLACEHOLDERS or not re.fullmatch(pattern, value):
                    return None
                return value
        return None

    if field("build", r"\S+") is None:
        problems.append("build: line missing, empty or a placeholder")
    if field("commit", r"[0-9a-fA-F]{7,40}") is None:
        problems.append("commit: line missing, a placeholder or not a commit hash")
    sections, current = {}, None
    for line in lines:
        heading = re.match(r"^(#{1,6})\s*Q([1-9])\b", line)
        if heading:
            current = int(heading.group(2))
            sections.setdefault(current, [])
        elif re.match(r"^#{1,6}\s", line):
            current = None
        elif current is not None:
            sections[current].append(line)
    for question in range(1, 10):
        if question not in sections:
            problems.append(f"Q{question}: no section")
            continue
        values = [clean(m.group(1)) for line in sections[question]
                  if (m := re.match(r"^\s*(?:[-*]\s*)?measured:\s*(.*)$", line, re.IGNORECASE))]
        if not values or all(v.lower() in PLACEHOLDERS for v in values):
            problems.append(f"Q{question}: no measured value")
    for bar in ("300", "150"):
        verdicts = [clean(m.group(1)).lower() for line in lines
                    if (m := re.match(rf"^\s*(?:[-*]\s*)?bar\s+{bar}\s*m:\s*(.*)$", line, re.IGNORECASE))]
        if not verdicts or any(v not in ("pass", "fail") for v in verdicts):
            problems.append(f"bar {bar} m: no pass or fail")
    for problem in problems:
        print(f"FAIL {path.name}: {problem}")
    if not problems:
        print(f"PASS {path.name}: build, commit, Q1 to Q9 measured, both bars judged")
    return 1 if problems else 0


def main(argv=None):
    parser = argparse.ArgumentParser(prog="report.py", description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    summary = sub.add_parser("summary", help="measured value of Q1 to Q9 per protocol phase")
    summary.add_argument("logs", nargs="+")
    check = sub.add_parser("check", help="check the pilot report")
    check.add_argument("report")
    outing = sub.add_parser("outing", help="check every phone-less outing")
    outing.add_argument("--logs", required=True)
    outing.add_argument("--since", help="only lines at or after this ISO 8601 time, e.g. 2026-11-23T00:00:00Z")
    outing.add_argument("--hub", action="store_true",
                        help="check delivery on the hub's database, read-only over ssh (see tools/pilot/hubdb.py)")
    outing.add_argument("--hub-db", help="read this local copy of the hub database instead of ssh (TRACKEX_HUB_DB)")
    outing.add_argument("--hub-api", action="store_true", help="check delivery through the hub API instead (needs a tool bearer)")
    outing.add_argument("--hub-url", help="hub base URL for --hub-api (default TRACKEX_HUB_URL)")
    outing.add_argument("--fingerprint", help="SHA-256 fingerprint of the hub certificate (https)")
    outing.add_argument("--token-ref", default=os.environ.get("TRACKEX_HUB_TOKEN_REF"),
                        help="1Password reference of the tool bearer, read through op-cached (default TRACKEX_HUB_TOKEN_REF)")
    zone = sub.add_parser("zone-sleep", help="check every zone stay")
    zone.add_argument("--logs", required=True)
    zone.add_argument("--since", help="only lines at or after this ISO 8601 time")
    candidate = sub.add_parser("candidate", help="write coordinate-free candidate evidence")
    candidate.add_argument("--logs", required=True)
    candidate.add_argument("--mode", choices=("synthetic", "field"), required=True)
    candidate.add_argument("--outstanding-batches", type=nonnegative_int)
    candidate.add_argument("--alert", choices=("shown", "absent"))
    candidate.add_argument("--map", choices=("updated", "saved", "held", "failed"))
    candidate.add_argument("--health-progress", choices=("counted", "unchanged"))
    candidate.add_argument("--foreground-response", choices=("responsive", "blocked"))
    args = parser.parse_args(argv)
    handlers = {"summary": cmd_summary, "check": cmd_check, "outing": cmd_outing, "zone-sleep": cmd_zone_sleep,
                "candidate": cmd_candidate}
    try:
        return handlers[args.command](args)
    except InputError as error:
        print(f"ERROR {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
