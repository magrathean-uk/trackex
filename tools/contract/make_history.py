#!/usr/bin/env python3
"""Build the hand-computed history day in fixtures/history/ from its scenario.

Usage: `python3 tools/contract/make_history.py` rewrites the files; `--check` exits 1 when
any committed file differs from what the scenario and reference.py produce (run by the
unit tests, so the fixtures and the documented arithmetic cannot drift apart).

Scenario (local metres east x and north y of an arbitrary origin; no real place):
  zone Z: centre (1000, 0), radius 150 m. Applied on the phone before upload, so the batch
          already holds the synthetic edge points, the break and the keep flags.
  A  07:00:00Z  phone east along y=0 from x=0 to x=800, every 100 m and 20 s, then a synthetic
                edge point at x=850 (the raw points at 900 to 1100 lay inside Z and were dropped).
  B  07:03:50Z  synthetic edge point x=1150 with break_before, then x=1200..2000; the last point
                carries the `arrived` event (a stop marker: stored and counted, never drawn).
  H  07:00:20Z  three health points 5 m north of A at x=100..300: hidden by the phone points
                (overlap within 120 s) but counted in point_count.
  C  09:00:00Z  `left` event at x=2000 (a stop marker), east to x=2800, a detour at y=+40 over x=2900..3100
                around circle D, back to y=0 at x=3200 and on to x=4000.
  E  13:00:00Z  north along x=3000 from y=-400 to y=400; y=-100 and y=0 lie inside D.
  D  circle centre (3000, -80), radius 100 m: deleted with POST /v1/points/delete-area after
     the batch was ingested. The straight chord of the C detour would cross D; the detour's raw
     edges do not.
"""
import copy
import json
import math
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import reference as ref  # noqa: E402

ORIGIN = (50.0, 10.0)
OFFSET_MIN = 60
DAY = "2026-06-14"
DEVICE = "fixture-phone"
ZONE = (1000.0, 0.0, 150.0)
DELETED = (3000.0, -80.0, 100.0)
STEP_S = 20


def root():
    return os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))


def latlon(x, y):
    lat, lon = ref.unproject(ORIGIN[0], ORIGIN[1], x, y)
    return round(lat, 7), round(lon, 7)


def circle(c):
    lat, lon = latlon(c[0], c[1])
    return {"lat": lat, "lon": lon, "radius_m": c[2]}


def ts(base, seconds):
    dt = ref.parse_utc(base) + ref.timedelta(seconds=seconds)
    return ref.format_utc(dt)


def bearing(a, b):
    ang = math.degrees(math.atan2(b[0] - a[0], b[1] - a[1])) % 360
    return round(ang, 1)


def make_point(x, y, t, source="phone", speed=5.0, course=90.0, **flags):
    lat, lon = latlon(x, y)
    return {
        "timestamp": t,
        "utc_offset_min": OFFSET_MIN,
        "lat": lat,
        "lon": lon,
        "altitude": 200.0,
        "horizontal_accuracy": 5.0,
        "speed": speed,
        "course": course,
        "source": source,
        "event": flags.get("event"),
        "synthetic": flags.get("synthetic", False),
        "break_before": flags.get("break_before", False),
        "keep": False,
        "device_id": DEVICE,
    }


def walk(xy, base, start_s=0, first_event=None, last_event=None):
    """Points along a polyline of waypoints, one per waypoint, STEP_S apart."""
    pts = []
    for i, (x, y) in enumerate(xy):
        nxt = xy[i + 1] if i + 1 < len(xy) else None
        prv = xy[i - 1] if i > 0 else None
        if nxt:
            course = bearing((x, y), nxt)
        else:
            course = bearing(prv, (x, y))
        seg = (x - prv[0], y - prv[1]) if prv else (nxt[0] - x, nxt[1] - y)
        speed = round(math.hypot(*seg) / STEP_S, 2)
        event = first_event if i == 0 else (last_event if i == len(xy) - 1 else None)
        pts.append(make_point(x, y, ts(base, start_s + i * STEP_S), speed=speed, course=course, event=event))
    return pts


def scenario():
    """Return (ingested points in upload order, zone circle, deleted circle)."""
    zone, deleted = circle(ZONE), circle(DELETED)
    a = walk([(x, 0.0) for x in range(0, 900, 100)], "2026-06-14T07:00:00Z")
    a.append(make_point(850.0, 0.0, ts("2026-06-14T07:00:00Z", 170), synthetic=True))
    b = [make_point(1150.0, 0.0, ts("2026-06-14T07:00:00Z", 230), synthetic=True, break_before=True)]
    b += walk([(x, 0.0) for x in range(1200, 2100, 100)], "2026-06-14T07:04:00Z", last_event="arrived")
    h = [
        make_point(x, 5.0, ts("2026-06-14T07:00:00Z", 20 * (i + 1)), source="health")
        for i, x in enumerate((100.0, 200.0, 300.0))
    ]
    c_xy = [(x, 0.0) for x in range(2000, 2900, 100)]
    c_xy += [(2900.0, 40.0), (3000.0, 40.0), (3100.0, 40.0)]
    c_xy += [(x, 0.0) for x in range(3200, 4100, 100)]
    c = walk(c_xy, "2026-06-14T09:00:00Z", first_event="left")
    e = walk([(3000.0, y) for y in range(-400, 500, 100)], "2026-06-14T13:00:00Z")
    uploaded = a + b + h + c + e
    # The phone's ZoneFilter set keep for zone Z before upload.
    ref.mark_keep(uploaded, [zone])
    return sorted(uploaded, key=ref.sort_key), zone, deleted


def to_overland(p):
    local = ref.parse_utc(p["timestamp"]) + ref.timedelta(minutes=p["utc_offset_min"])
    props = {
        "timestamp": local.strftime("%Y-%m-%dT%H:%M:%S") + "+01:00",
        "speed": p["speed"],
        "horizontal_accuracy": p["horizontal_accuracy"],
        "altitude": p["altitude"],
        "course": p["course"],
        "device_id": p["device_id"],
        "trackex_source": p["source"],
    }
    if p["event"]:
        props["trackex_event"] = p["event"]
    for flag, key in (("synthetic", "trackex_synthetic"), ("break_before", "trackex_break"), ("keep", "trackex_keep")):
        if p[flag]:
            props[key] = True
    return {"type": "Feature", "geometry": {"type": "Point", "coordinates": [p["lon"], p["lat"]]}, "properties": props}


def public(p):
    return {k: v for k, v in p.items() if k != "device_id"}


def build():
    """Return {relative path: JSON value} for every generated history fixture."""
    uploaded, zone, deleted_circle = scenario()
    stored = copy.deepcopy(uploaded)
    remaining, deleted = ref.delete_area(stored, deleted_circle)
    days = ref.by_day(remaining)
    assert list(days) == [DAY], days.keys()
    files = {
        "overland-batch--zone-day.json": {"locations": [to_overland(p) for p in uploaded]},
        "zones--zone-day.json": {"zones": [zone]},
        "delete-area--detour-circle.json": deleted_circle,
        "deleted--detour-circle.json": {"deleted": deleted},
        "days--zone-day.json": {"days": [ref.day_summary(DAY, days[DAY])], "cursor": None},
        "day-detail--zone-day.json": {"date": DAY, "points": [public(p) for p in remaining], "cursor": None},
    }
    for level in (0, 3):
        files[f"tracks--zone-day-level{level}.json"] = {
            "type": "FeatureCollection",
            "period": "day",
            "at": DAY,
            "level": level,
            "features": [ref.day_track(DAY, days[DAY], level, days)],
            "cursor": None,
        }
    return {os.path.join("fixtures", "history", "valid", k): v for k, v in files.items()}


def dump(value):
    return json.dumps(value, indent=2, ensure_ascii=False) + "\n"


def main(argv):
    check_only = "--check" in argv
    stale = []
    for rel, value in build().items():
        path = os.path.join(root(), rel)
        text = dump(value)
        current = None
        if os.path.exists(path):
            with open(path, encoding="utf-8") as f:
                current = f.read()
        if current != text:
            stale.append(rel)
            if not check_only:
                os.makedirs(os.path.dirname(path), exist_ok=True)
                with open(path, "w", encoding="utf-8") as f:
                    f.write(text)
    if check_only and stale:
        for rel in stale:
            print(f"FAIL {rel} differs from the scenario")
        return 1
    print("history fixtures " + ("up to date" if not stale else f"written: {len(stale)}"))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
