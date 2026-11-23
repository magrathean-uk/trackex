#!/usr/bin/env python3
"""Checks one day on the hub's SQLite database, read-only (the default route of tools/e2e/day-check.sh).

    day_check_db.py <YYYY-MM-DD> --zones <file>

Fails (exit 1) when the day has no points, a point lies inside a zone, or a cached line of day_geometry at a level
(0 to 3) enters a zone. A level the hub has not cached yet is noted, not failed. Exit 2 is bad input or an
unreadable database. The database is read through tools/pilot/hubdb.py (ssh and sqlite3 -readonly, or
TRACKEX_HUB_DB=<copy>). Output names counts and levels, never coordinates.
"""

import json
import math
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "pilot"))
import hubdb  # noqa: E402

EARTH_RADIUS_M = 6371008.8  # Contract.earthRadiusMetres
RIM_TOLERANCE_M = 0.1  # Contract.rimToleranceMetres
RADIUS_RANGE_M = (1.0, 100000.0)


class Usage(Exception):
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


def check(day, zones):
    failures, notes = [], []
    points = hubdb.rows(f"SELECT lat, lon FROM points WHERE day = '{day}';")
    if not points:
        failures.append(f"day {day} has no points")
    for index, zone in enumerate(zones, 1):
        count = sum(1 for lat, lon in points if inside(float(lat), float(lon), zone))
        if count:
            failures.append(f"{count} point(s) lie inside zone {index}")
    line_count = 0
    for level in range(4):
        found = hubdb.rows(f"SELECT geojson FROM day_geometry WHERE day = '{day}' AND level = {level};")
        if not found:
            notes.append(f"level {level} not cached")
            continue
        try:
            lines = json.loads(found[0][0])["geometry"]["coordinates"]
        except (ValueError, TypeError, KeyError) as error:
            raise hubdb.HubDBError(f"day_geometry level {level} is unreadable ({type(error).__name__})") from error
        line_count += len(lines)
        for index, zone in enumerate(zones, 1):
            count = sum(1 for line in lines if line and enters(line, zone))
            if count:
                failures.append(f"{count} line(s) at level {level} enter zone {index}")
    return points, line_count, failures, notes


def main(argv):
    try:
        if len(argv) != 3 or argv[1] != "--zones" or not re.fullmatch(r"\d{4}-\d{2}-\d{2}", argv[0]):
            raise Usage("usage: day_check_db.py <YYYY-MM-DD> --zones <file>")
        day, zones = argv[0], load_zones(argv[2])
        points, line_count, failures, notes = check(day, zones)
    except Usage as error:
        print(f"day-check: {error}", file=sys.stderr)
        return 2
    except hubdb.HubDBError as error:
        print(f"day-check: {error}", file=sys.stderr)
        return 2
    if failures:
        print(f"day-check {day}: " + "; ".join(failures + notes), file=sys.stderr)
        return 1
    extra = f" ({'; '.join(notes)})" if notes else ""
    print(f"day-check {day}: {len(points)} points and {line_count} lines at levels 0-3 stay outside {len(zones)} zone(s){extra}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
