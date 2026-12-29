#!/usr/bin/env python3
"""Checks one day on the hub's SQLite database, read-only (the default route of tools/e2e/day-check.sh).

    day_check_db.py <YYYY-MM-DD> --zones <file>

Exit 1: the day has no points, a point lies inside a zone, or a cached line of day_geometry at a level (0 to 3)
enters a zone. Exit 3: a level could not be judged (not cached, or its cache is unreadable or stale; the hub builds
it only on the API route, and this route never writes), so run with TRACKEX_DAYCHECK_ROUTE=api. Exit 2: bad input
(a zones file that holds no zone included) or an unreadable database. A cached empty level is an empty string with
vertex_count 0. A zones file or a cached feature that names a member twice or holds NaN or Infinity is refused, a zone
value must be a JSON number, and a cache whose vertex_count differs from its lines cannot be judged.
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
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "contract"))
import hubdb  # noqa: E402
import reference as ref  # noqa: E402

RADIUS_RANGE_M = (10.0, 5000.0)  # Contract.circleRadiusRange
LEVELS = range(4)


class Usage(Exception):
    pass


class Unjudged(Exception):
    pass


class Ambiguous(ValueError):
    pass


def unique_members(pairs):
    members = dict(pairs)
    if len(members) != len(pairs):
        raise Ambiguous("a member is named twice")
    return members


def refuse_constant(_):
    raise Ambiguous("a value is not a finite number")


def strict_json(text):
    """json.loads, but refusing what it would otherwise accept silently: a repeated member, NaN and Infinity."""
    return json.loads(text, object_pairs_hook=unique_members, parse_constant=refuse_constant)


def load_zones(path):
    try:
        data = strict_json(Path(path).read_text(encoding="utf-8"))
    except Ambiguous as error:
        raise Usage(f"zones file: {error}") from error
    except (OSError, ValueError, RecursionError) as error:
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
            values = [entry[k] for k in ("lat", "lon", "radius_m")]
            if not numbers(values, 3):
                raise ValueError("not finite numbers")
        except (KeyError, TypeError, ValueError, OverflowError) as error:
            raise Usage("invalid zone entry in zones file") from error
        lat, lon, radius = values
        if not (-90 <= lat <= 90 and -180 <= lon <= 180 and RADIUS_RANGE_M[0] <= radius <= RADIUS_RANGE_M[1]):
            raise Usage("invalid zone entry in zones file")
        zones.append((lat, lon, radius))
    return zones


def circle(zone):
    return {"lat": zone[0], "lon": zone[1], "radius_m": zone[2]}


def inside(lat, lon, zone):
    return ref.point_circle_gap({"lat": lat, "lon": lon}, circle(zone)) < 0


def enters(line, zone):
    """Whether a line of (lon, lat) pairs enters the zone, longitude taken the short way as the reference does."""
    points = [{"lat": lat, "lon": lon} for lon, lat in line]
    edges = zip(points, points[1:]) if len(points) > 1 else [(points[0], points[0])]
    return any(ref.edge_circle_gap(a, b, circle(zone)) < -ref.RIM_TOLERANCE_M for a, b in edges)


def numbers(value, count):
    """Whether value is a list of exactly count finite numbers; a JSON true or false is not a number."""
    return isinstance(value, list) and len(value) == count and all(
        isinstance(n, (int, float)) and not isinstance(n, bool) and math.isfinite(n) for n in value)


def position(value):
    """Whether value is a [lon, lat] pair within the ranges the hub stores."""
    return numbers(value, 2) and -180 <= value[0] <= 180 and -90 <= value[1] <= 90


def readable_description(line):
    """Whether the hub reads this line description: a source, and a speed and a box that may be null or absent."""
    speed, box = line.get("mean_speed_mps"), line.get("bbox")
    return isinstance(line["source"], str) and (speed is None or numbers([speed], 1)) and (box is None or numbers(box, 4))


def cached_lines(level, vertex_count, text):
    """The lines of one cached level, as the hub's parse_feature reads them; Unjudged when the hub would rebuild."""
    if int(vertex_count) == 0:
        return []  # the tracks endpoint skips the level; a cached empty level is such a row
    try:
        feature = strict_json(text)
        lines = feature["geometry"]["coordinates"]
        described = feature["properties"]["lines"]
        if not isinstance(lines, list) or not isinstance(described, list) or len(lines) != len(described):
            raise ValueError("lines")
        if not all(isinstance(line, list) and line and all(position(p) for p in line) for line in lines):
            raise ValueError("coordinates")
        if not all(readable_description(line) for line in described):
            raise ValueError("descriptions")
        if sum(len(line) for line in lines) != int(vertex_count):  # the hub writes the sum
            raise ValueError("vertex count")
    except (ValueError, TypeError, KeyError, AttributeError, OverflowError, RecursionError) as error:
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
            count = sum(1 for line in lines if enters(line, zone))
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
