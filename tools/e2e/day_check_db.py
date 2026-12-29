#!/usr/bin/env python3
"""Checks one day on the hub's SQLite database, read-only (the default route of tools/e2e/day-check.sh).

    day_check_db.py <YYYY-MM-DD> --zones <file>

Exit 1: the day has no points, a point lies inside a zone, or a cached line of day_geometry at a level (0 to 3)
enters a zone. Exit 3: a level could not be judged (not cached, or its cache is unreadable or stale; the hub builds
it only on the API route, and this route never writes), so run with TRACKEX_DAYCHECK_ROUTE=api. Exit 2: bad input
(a zones file that holds no zone included) or an unreadable database. A cached empty string is a cached empty level.
Rows with vertex_count 0 are skipped, as the hub's tracks endpoint skips them. The database is read through tools/pilot/hubdb.py (ssh and sqlite3 -readonly,
or TRACKEX_HUB_DB=<copy>). Output names counts and levels, never coordinates.
"""

import datetime as dt
import json
import math
import re
import sys
from pathlib import Path

sys.dont_write_bytecode = True  # before the import below: -I ignores PYTHONDONTWRITEBYTECODE
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "pilot"))
import hubdb  # noqa: E402

EARTH_RADIUS_M = 6371008.8  # Contract.earthRadiusMetres
RIM_TOLERANCE_M = 0.1  # Contract.rimToleranceMetres
RADIUS_RANGE_M = (10.0, 5000.0)  # Contract.circleRadiusRange
LEVELS = range(4)


class Usage(Exception):
    pass


class Unjudged(Exception):
    pass


def load_zones(path):
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        raise Usage(f"cannot read zones file {path}") from error
    if isinstance(data, dict):
        data = data.get("zones")
    if not isinstance(data, list):
        raise Usage("zones file must be a JSON array of {lat, lon, radius_m}")
    if not data:  # every check would pass without looking at anything
        raise Usage("the zones file holds no zone, so there is nothing to check")
    zones = []
    for entry in data:
        try:
            lat, lon, radius = (float(entry[k]) for k in ("lat", "lon", "radius_m"))
        except (KeyError, TypeError, ValueError) as error:
            raise Usage("invalid zone entry in zones file") from error
        if not (-90 <= lat <= 90 and -180 <= lon <= 180 and RADIUS_RANGE_M[0] <= radius <= RADIUS_RANGE_M[1]):
            raise Usage("invalid zone entry in zones file")
        zones.append((lat, lon, radius))
    return zones


def offset(lat, lon, zone):
    lat0 = math.radians(zone[0])
    return (math.radians(lon - zone[1]) * math.cos(lat0) * EARTH_RADIUS_M, math.radians(lat - zone[0]) * EARTH_RADIUS_M)


def segment_distance(zone, a, b):
    """Distance from the zone centre to the segment a-b, both given as (lon, lat)."""
    px, py = offset(a[1], a[0], zone)
    qx, qy = offset(b[1], b[0], zone)
    dx, dy = qx - px, qy - py
    length2 = dx * dx + dy * dy
    t = min(max(-(px * dx + py * dy) / length2, 0.0), 1.0) if length2 > 0 else 0.0
    return math.hypot(px + t * dx, py + t * dy)


def inside(lat, lon, zone):
    x, y = offset(lat, lon, zone)
    return math.hypot(x, y) < zone[2]


def enters(line, zone):
    limit = zone[2] - RIM_TOLERANCE_M
    if len(line) == 1:
        return segment_distance(zone, line[0], line[0]) < limit
    return any(segment_distance(zone, a, b) < limit for a, b in zip(line, line[1:]))


def numbers(value, count):
    """Whether value is a list of exactly count finite numbers; a JSON true or false is not a number."""
    return isinstance(value, list) and len(value) == count and all(
        isinstance(n, (int, float)) and not isinstance(n, bool) and math.isfinite(n) for n in value)


def readable_description(line):
    """Whether the hub reads this line description: a source, and a speed and a box that may be null or absent."""
    speed, box = line.get("mean_speed_mps"), line.get("bbox")
    return isinstance(line["source"], str) and (speed is None or numbers([speed], 1)) and (box is None or numbers(box, 4))


def cached_lines(level, vertex_count, text):
    """The lines of one cached level, as the hub's parse_feature reads them; Unjudged when the hub would rebuild."""
    if int(vertex_count) == 0:
        return []  # the tracks endpoint skips the level
    if text == "":
        return []  # a cached empty level
    try:
        feature = json.loads(text)
        lines = feature["geometry"]["coordinates"]
        described = feature["properties"]["lines"]
        if not isinstance(lines, list) or not isinstance(described, list) or len(lines) != len(described):
            raise ValueError("lines")
        if not all(isinstance(line, list) and all(numbers(p, 2) for p in line) for line in lines):
            raise ValueError("coordinates")
        if not all(readable_description(line) for line in described):
            raise ValueError("descriptions")
    except (ValueError, TypeError, KeyError, AttributeError, OverflowError) as error:
        raise Unjudged(f"level {level} cache is unreadable or stale; run with TRACKEX_DAYCHECK_ROUTE=api to rebuild it") from error
    return lines


def check(day, zones):
    failures = []
    points = hubdb.rows(f"SELECT lat, lon FROM points WHERE day = '{day}';")
    if not points:
        failures.append(f"day {day} has no points")
    for index, zone in enumerate(zones, 1):
        count = sum(1 for lat, lon in points if inside(float(lat), float(lon), zone))
        if count:
            failures.append(f"{count} point(s) lie inside zone {index}")
    cached = {}
    for level, vertex_count, text in hubdb.rows(
            f"SELECT level, vertex_count, geojson FROM day_geometry WHERE day = '{day}';"):
        cached[int(level)] = (vertex_count, text)
    line_count, unjudged = 0, []
    for level in LEVELS:
        if level not in cached:
            if points:
                unjudged.append(f"level {level} not cached; run with TRACKEX_DAYCHECK_ROUTE=api to build it")
            continue
        try:
            lines = cached_lines(level, *cached[level])
        except Unjudged as error:
            unjudged.append(str(error))
            continue
        line_count += len(lines)
        for index, zone in enumerate(zones, 1):
            count = sum(1 for line in lines if line and enters(line, zone))
            if count:
                failures.append(f"{count} line(s) at level {level} enter zone {index}")
    return points, line_count, failures, unjudged


def main(argv):
    try:
        if len(argv) != 3 or argv[1] != "--zones" or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", argv[0]):
            raise Usage("usage: day_check_db.py <YYYY-MM-DD> --zones <file>")
        try:
            dt.date.fromisoformat(argv[0])
        except ValueError as error:
            raise Usage("usage: day_check_db.py <YYYY-MM-DD> --zones <file> (not a calendar date)") from error
        day, zones = argv[0], load_zones(argv[2])
        points, line_count, failures, unjudged = check(day, zones)
    except (Usage, hubdb.HubDBError) as error:
        print(f"day-check: {error}", file=sys.stderr)
        return 2
    if failures:
        print(f"day-check {day}: " + "; ".join(failures + unjudged), file=sys.stderr)
        return 1
    if unjudged:
        print(f"day-check {day}: cannot judge: " + "; ".join(unjudged), file=sys.stderr)
        return 3
    print(f"day-check {day}: {len(points)} points and {line_count} lines at levels 0-3 stay outside {len(zones)} zone(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
