"""Reference arithmetic for docs/api/hub-v1.md (interfaces 3, 4 and 5).

It exists to compute and cross-check the expected history fixtures; it is not the hub.
Points are dicts in the interface 1 JSON form (docs/api/schemas/point.schema.json) plus
`device_id`. Every constant here is quoted in hub-v1.md and swift-seams.md.
"""
import math
import re
from functools import lru_cache
from datetime import datetime, timedelta, timezone

EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)

EARTH_RADIUS_M = 6371008.8
SEGMENT_GAP_S = 600
OVERLAP_GAP_S = 120
TOLERANCES_M = (2.0, 8.0, 25.0, 60.0)  # simplification levels 0, 1, 2, 3
KEEP_MARGIN_M = TOLERANCES_M[3]
# Point speeds above this, metres per second, are unknown in a day's maximum, and an edge that needs a higher one
# ends its segment (hub MAX_PLAUSIBLE_SPEED_MPS).
MAX_PLAUSIBLE_SPEED_MPS = 340.0
VISIT_RADIUS_M = 50.0
# Largest zone or deleted-area radius.
MAX_CIRCLE_RADIUS_M = 5000.0
# Longest simplified chord: tiles draw no segment of 5 km or more, so a continuous route keeps drawing.
MAX_CHORD_M = 4000.0
# Every this many points of a segment (index a multiple of it) is a forced vertex, bounding simplification work.
MAX_STRETCH_POINTS = 256
# A line touching a rim within this distance (coordinate rounding) does not enter the circle.
RIM_TOLERANCE_M = 0.1
# Longest simplified chord per level (M6): a longer chord splits at its stretch's middle point.
MAX_HOP_M = (MAX_CHORD_M, 1000.0, 2000.0, MAX_CHORD_M)
# Sharpest turn, degrees, a level drops at the point farthest from a chord (M6); level 0 guards nothing.
MAX_DROPPED_TURN_DEG = (180.0, 60.0, 60.0, 60.0)
# The curve guard looks only at a point at least this fraction of the tolerance off its chord.
CURVE_GUARD_FLOOR = 0.5
# A Watch privacy gap breaks a later same-day edge only within this span (the longest UTC span of a local day).
WATCH_GAP_DAY_SPAN_MS = 52 * 3600 * 1000
# Instants of accepted points: 0001-01-01T00:00:00.000Z to 9999-12-31T23:59:59.999Z, epoch ms. The phone has no
# year 0; a key deletion may still name a point of year 0000 that an older hub stored.
MIN_INSTANT_MS = -62_135_596_800_000
MAX_INSTANT_MS = 253_402_300_799_999
# A request body may pause for at most the first and take at most the second in all, or the reply is
# 408 request_timeout.
BODY_IDLE_DEADLINE_S = 15
BODY_TOTAL_DEADLINE_S = 120
SOURCE_PRIORITY = ("phone", "watch", "health", "gpx", "timeline", "overland")
# gpx and timeline share the "files" rank.
SOURCE_RANK = {"phone": 0, "watch": 1, "health": 2, "gpx": 3, "timeline": 3, "overland": 4}
# Interface 2 (DEC-054): imported points are keyed under this device_id, whatever install sent them.
IMPORT_DEVICE_ID = "import"
IMPORT_SOURCES = ("health", "gpx", "timeline")


# Interface 7: largest watch seq, last_seq or acked_seq (2^53 - 1).
MAX_WATCH_SEQ = 2**53 - 1


def upload_device_id(source, install_id, watch_install=None):
    """The device_id the phone sends, and the hub stores, for a point of `source`: `import` for imports, the watch
    install of its batch for a watch point (DEC-059; the phone install when none was recorded), else the phone install."""
    if source in IMPORT_SOURCES:
        return IMPORT_DEVICE_ID
    if source == "watch" and watch_install is not None:
        return watch_install
    return install_id


# ---------------------------------------------------------------- time and day keys

# A deletion key's timestamp: interface 1 UTC form, years 0000 to 9999.
KEY_TIMESTAMP_RE = re.compile(r"(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,3}))?Z", re.ASCII)


def legacy_key_ms(ts):
    """Epoch ms of a deletion key or of a point an older hub stored. It may lie in year 0000, which `datetime`
    cannot hold, so the date is counted in integers (proleptic Gregorian, as the hub does)."""
    m = KEY_TIMESTAMP_RE.fullmatch(ts)
    if not m:
        raise ValueError(f"{ts!r} is not a UTC timestamp")
    year, month, day, hour, minute, second = (int(g) for g in m.groups()[:6])
    leap = year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)
    lengths = (31, 29 if leap else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31)
    if not (1 <= month <= 12 and 1 <= day <= lengths[month - 1] and hour < 24 and minute < 60 and second < 60):
        raise ValueError(f"{ts!r} names an impossible date or time")
    y = year - (month <= 2)
    day_of_year = (153 * ((month + 9) % 12) + 2) // 5 + day - 1
    days = y // 400 * 146_097 + y % 400 * 365 + y % 400 // 4 - y % 400 // 100 + day_of_year - 719_468
    return (days * 86_400 + hour * 3600 + minute * 60 + second) * 1000 + int((m.group(7) or "").ljust(3, "0"))


@lru_cache(maxsize=4096)
def parse_utc(ts):
    """The instant of an ISO 8601 timestamp. As the hub does, keep the first three fraction digits and drop the
    rest (never round), however many there are."""
    ts = ts.replace("Z", "+0000")
    if "." not in ts:
        return datetime.strptime(ts, "%Y-%m-%dT%H:%M:%S%z")
    head, rest = ts.split(".", 1)
    digits = ""
    while rest and rest[0].isdigit():
        digits, rest = digits + rest[0], rest[1:]
    millis = int(digits[:3].ljust(3, "0"))
    return datetime.strptime(f"{head}.{millis * 1000:06d}{rest}", "%Y-%m-%dT%H:%M:%S.%f%z")


def format_utc(dt):
    dt = dt.astimezone(timezone.utc)
    ms = dt.microsecond // 1000
    # strftime's %Y does not pad years below 1000 on every platform.
    base = f"{dt.year:04d}-{dt:%m-%dT%H:%M:%S}"
    return f"{base}.{ms:03d}Z" if ms else f"{base}Z"


def epoch_ms(p):
    if p["timestamp"].startswith("0000-"):  # only an older hub stored these; new points are refused
        return legacy_key_ms(p["timestamp"])
    dt = parse_utc(p["timestamp"])
    return (dt - EPOCH) // timedelta(milliseconds=1)


def instant_in_range(ms, offset_min=0):
    """Whether both the instant `ms` (epoch ms) and its local time at `offset_min` lie in years 0001 to 9999; the
    phone and the hub refuse a new point with any other timestamp."""
    return all(MIN_INSTANT_MS <= t <= MAX_INSTANT_MS for t in (ms, ms + offset_min * 60_000))


def day_key(p):
    local = parse_utc(p["timestamp"]) + timedelta(minutes=p["utc_offset_min"])
    return f"{local.year:04d}-{local:%m-%d}"


def sort_key(p):
    return (epoch_ms(p), SOURCE_RANK[p["source"]], p.get("device_id", ""))


# ---------------------------------------------------------------- geometry

def haversine_m(a, b):
    lat1, lon1, lat2, lon2 = map(math.radians, (a["lat"], a["lon"], b["lat"], b["lon"]))
    h = math.sin((lat2 - lat1) / 2) ** 2 + math.cos(lat1) * math.cos(lat2) * math.sin((lon2 - lon1) / 2) ** 2
    return 2 * EARTH_RADIUS_M * math.asin(min(1.0, math.sqrt(h)))


def unwrapped(lon, reference):
    """lon, or the same meridian 360 degrees east or west, whichever lies within 180 degrees of
    reference: longitude differences run the short way round (unchanged away from the antimeridian)."""
    d = lon - reference
    if d > 180:
        return lon - 360 * math.floor((d + 180) / 360)
    if d < -180:
        return lon + 360 * math.floor((180 - d) / 360)
    return lon


def project(origin_lat, origin_lon, lat, lon):
    """Local equirectangular metres around an origin, longitude the short way."""
    return _plane(origin_lat, origin_lon, lat, unwrapped(lon, origin_lon))


def _plane(origin_lat, origin_lon, lat, lon):
    """project for a longitude already placed the way it should run (no unwrapping)."""
    x = math.radians(lon - origin_lon) * EARTH_RADIUS_M * math.cos(math.radians(origin_lat))
    y = math.radians(lat - origin_lat) * EARTH_RADIUS_M
    return x, y


def unproject(origin_lat, origin_lon, x, y):
    lat = origin_lat + math.degrees(y / EARTH_RADIUS_M)
    lon = origin_lon + math.degrees(x / (EARTH_RADIUS_M * math.cos(math.radians(origin_lat))))
    return lat, lon


def point_segment_distance(p, a, b):
    """Planar distance from p to the closed segment ab."""
    ax, ay = a
    bx, by = b
    px, py = p
    dx, dy = bx - ax, by - ay
    if dx == 0 and dy == 0:
        return math.hypot(px - ax, py - ay)
    t = max(0.0, min(1.0, ((px - ax) * dx + (py - ay) * dy) / (dx * dx + dy * dy)))
    return math.hypot(px - (ax + t * dx), py - (ay + t * dy))


def edge_circle_gap(a, b, circle):
    """Metres between the raw edge a-b (points) and the circle's rim; negative when it enters."""
    # b is placed the short way from a; the pair then moves together by the shift that brings its
    # midpoint within half a world of the centre, so both orders measure alike.
    b_short = unwrapped(b["lon"], a["lon"])
    middle = (a["lon"] + b_short) / 2
    shift = unwrapped(middle, circle["lon"]) - middle
    pa = _plane(circle["lat"], circle["lon"], a["lat"], a["lon"] + shift)
    pb = _plane(circle["lat"], circle["lon"], b["lat"], b_short + shift)
    return point_segment_distance((0.0, 0.0), pa, pb) - circle["radius_m"]


def point_circle_gap(p, circle):
    return edge_circle_gap(p, p, circle)


# ---------------------------------------------------------------- interface 5 flags

def source_sequences(points):
    """Points grouped by source, each in time order: the neighbour relation of interfaces 3 and 5."""
    seqs = {}
    for p in sorted(points, key=sort_key):
        seqs.setdefault(p["source"], []).append(p)
    return seqs


def mark_keep(points, circles):
    """Set keep on every point that, or whose raw edge to a neighbour, is within KEEP_MARGIN_M of a circle."""
    for seq in source_sequences(points).values():
        for i, p in enumerate(seq):
            near = any(point_circle_gap(p, c) <= KEEP_MARGIN_M for c in circles)
            for j in (i - 1, i + 1):
                if 0 <= j < len(seq):
                    near = near or any(edge_circle_gap(p, seq[j], c) <= KEEP_MARGIN_M for c in circles)
            if near:
                p["keep"] = True


def delete_area(points, circle, deleted_keys=(), before_ms=None):
    """Apply interface 5 delete-area: return (remaining points, deleted count). `deleted_keys`
    holds the (device_id, epoch ms, source) tombstones already recorded. With the cutoff `before_ms`
    (a re-sent deletion) only the points before it take part: a later one stays as it is, except
    that the first of its source breaks when it directly follows a removed point."""
    later = [] if before_ms is None else [p for p in points if epoch_ms(p) >= before_ms]
    if later:
        points = [p for p in points if epoch_ms(p) < before_ms]
    remaining, deleted, tombstones = [], 0, list(deleted_keys)
    ends_removed = set()
    for source, seq in source_sequences(points).items():
        removed_before = False
        prev = None
        for p in seq:
            if point_circle_gap(p, circle) < 0:
                deleted += 1
                removed_before = True
                tombstones.append((p.get("device_id", ""), epoch_ms(p), p["source"]))
                continue
            if removed_before or (prev is not None and edge_circle_gap(prev, p, circle) < 0):
                p["break_before"] = True
            removed_before = False
            prev = p
            remaining.append(p)
        if removed_before:
            ends_removed.add(source)
    mark_keep(remaining, [circle])
    guard_drawn_edges(remaining, circle, tombstones, purged_runs(points, circle))
    for source, seq in source_sequences(later).items():
        if source in ends_removed:
            seq[0]["break_before"] = True
    return sorted(remaining + later, key=sort_key), deleted


def purged_runs(points, circle):
    """The (device_id, first ms, last ms) runs a delete-area of `circle` records (issue #270). A run is
    contiguous within one source sequence: per install, a run of removed points ends at the first remaining
    point of that source (any install), at the end of the source, or before a removed point more than
    SEGMENT_GAP_S after its last one, so two removed fixes months apart are two one-point runs. No
    coordinates are kept."""
    runs = set()
    for seq in source_sequences(points).values():
        open_runs = {}
        for p in seq:
            device, t = p.get("device_id", ""), epoch_ms(p)
            if point_circle_gap(p, circle) < 0:
                first, last = open_runs.get(device, (t, t))
                if t - last > SEGMENT_GAP_S * 1000:
                    runs.add((device, first, last))
                    first = t
                open_runs[device] = (first, t)
            else:
                runs.update((d, first, last) for d, (first, last) in open_runs.items())
                open_runs = {}
        runs.update((device, first, last) for device, (first, last) in open_runs.items())
    return sorted(runs)


def purged_between(a, b, runs):
    """Whether a purged run breaks the edge a-b (closed intervals). The hub has one owner whose phone and Watch
    travel together, so the time window is the private thing: an edge of the run's install breaks when it touches
    or spans the run, and an edge of another install breaks when it holds a boundary of the run (it starts before
    the run or ends after it). Another install's edge inside the run stays, so an hours-long run does not erase a
    Watch route recorded elsewhere in that window."""
    lo, hi = sorted((epoch_ms(a), epoch_ms(b)))
    installs = (a.get("device_id", ""), b.get("device_id", ""))
    return any(first <= hi and last >= lo and (device in installs or lo < first or hi > last)
               for device, first, last in runs)


def watch_gap_breaks(points, gaps):
    """Derive Watch privacy gaps (`POST /v1/ingest/watch-gaps`; (device_id, epoch ms) markers with no coordinates)
    from `points` (all stored points) as the hub does whenever geometry is built: return copies of the points, in the
    order given, with break_before set on each Watch
    point that is the first later Watch point of its install after a gap, whatever its local day, and on each Watch
    point whose install has a gap after its previous Watch point of the same local day (within
    WATCH_GAP_DAY_SPAN_MS), so neither day draws an edge across the gap. A break already stored stays; `points` is not
    changed, so a break derived before a nearer point arrived does not outlive it."""
    points = list(points)
    watch = sorted((p for p in points if p["source"] == "watch"), key=sort_key)
    marked = []
    for device, t in gaps:
        own = [p for p in watch if p.get("device_id", "") == device]
        later = [p for p in own if epoch_ms(p) > t]
        if later:
            marked.append(later[0])
        for p in later:
            pt = epoch_ms(p)
            if pt - t >= WATCH_GAP_DAY_SPAN_MS:
                continue
            same_day = [q for q in own if day_key(q) == day_key(p) and pt - WATCH_GAP_DAY_SPAN_MS < epoch_ms(q) < pt]
            if any(epoch_ms(q) <= t for q in same_day) and not any(t < epoch_ms(q) for q in same_day):
                marked.append(p)
    broken = {id(p) for p in marked}
    return [dict(p, break_before=True) if id(p) in broken else dict(p) for p in points]


def guard_drawn_edges(points, circle, deleted_keys, runs=()):
    """The delete-area rule on every edge a local day can draw: each pair of consecutive points of
    one source on the day (visit points skipped, hidden points included) that no break_before,
    tombstone or SEGMENT_GAP_S gap keeps apart. With mixed UTC offsets such a pair need not be
    neighbours in source order, and a point of another source between them keeps them apart only
    until an import undo removes it. An edge that enters the circle breaks before its later point;
    one within KEEP_MARGIN_M keeps both ends."""
    deleted = {}
    for _, t, source in deleted_keys:
        deleted.setdefault(source, []).append(t)
    for day_points in by_day(points).values():
        last = {}
        for b in sorted(day_points, key=sort_key):
            if b["event"] is not None:
                continue
            a = last.get(b["source"])
            last[b["source"]] = b
            if a is None or b["break_before"] or epoch_ms(b) - epoch_ms(a) > SEGMENT_GAP_S * 1000:
                continue
            if any(epoch_ms(a) < t < epoch_ms(b) for t in deleted.get(b["source"], ())):
                continue
            if purged_between(a, b, runs):
                continue
            gap = edge_circle_gap(a, b, circle)
            if gap < 0:
                b["break_before"] = True
            elif gap <= KEEP_MARGIN_M:
                a["keep"] = True
                b["keep"] = True


def delete_keys(points, source, run, timestamps):
    """Apply interface 5 delete-keys (an import undo, DEC-058, DEC-060). For each named key
    (IMPORT_DEVICE_ID, timestamp, source): a stored point whose `import_run` equals `run` is
    removed and the key tombstoned; no stored point tombstones the key; a stored point with
    another run, or none, stays and counts as kept (no tombstone). Every remaining point that
    followed a removed one in its source sequence gets break_before. Return (remaining points,
    deleted count, kept count, tombstoned keys)."""
    if source not in IMPORT_SOURCES:
        raise ValueError(f"{source!r} is not an import source")
    if not re.fullmatch(r"[A-Za-z0-9-]{1,64}", run):
        raise ValueError(f"{run!r} is not a run token")
    keys = {(IMPORT_DEVICE_ID, legacy_key_ms(t), source) for t in timestamps}
    stored = {(p.get("device_id", ""), epoch_ms(p), p["source"]) for p in points}
    tombstones = {k for k in keys if k not in stored}
    remaining, deleted, kept = [], 0, 0
    for seq in source_sequences(points).values():
        removed_before = False
        for p in seq:
            key = (p.get("device_id", ""), epoch_ms(p), p["source"])
            if key in keys:
                if p.get("import_run") == run:
                    deleted += 1
                    removed_before = True
                    tombstones.add(key)
                    continue
                kept += 1
            if removed_before:
                p["break_before"] = True
            removed_before = False
            remaining.append(p)
    return sorted(remaining, key=sort_key), deleted, kept, tombstones


# ---------------------------------------------------------------- interface 3 segments

def displayed(points):
    """Hide a point when a higher-priority source has a point within OVERLAP_GAP_S of it."""
    ordered = sorted(points, key=sort_key)
    out = []
    for p in ordered:
        t, rank = epoch_ms(p), SOURCE_RANK[p["source"]]
        hidden = any(
            SOURCE_RANK[q["source"]] < rank and abs(epoch_ms(q) - t) <= OVERLAP_GAP_S * 1000 for q in ordered
        )
        if not hidden:
            out.append(p)
    return out


def is_jump(a, b):
    """Whether b lies further from a, the displayed point before it, than MAX_PLAUSIBLE_SPEED_MPS could cover in the
    time between them, counted as at least one second (two fixes a moment apart differ by their accuracy, not by
    travel). One of the two is then a stray fix, so the edge is neither drawn nor counted."""
    seconds = max(epoch_ms(b) - epoch_ms(a), 1000) / 1000
    return haversine_m(a, b) > MAX_PLAUSIBLE_SPEED_MPS * seconds


def segments(day_points, deleted_keys=(), runs=()):
    """Split one local day's displayed points into route segments. `deleted_keys` holds
    (device_id, epoch ms, source) tombstones: two consecutive points of one source are split when
    a tombstone of that source lies strictly between them (DEC-060, derived, never stored).
    `runs` holds the purged runs of earlier area deletions (`purged_runs`): two consecutive points
    are split when a run breaks their edge (`purged_between`, issue #270), whenever they arrived. Watch privacy gaps arrive as break_before (`watch_gap_breaks`).
    Two consecutive points are split at a position jump too (`is_jump`).
    A visit point (event `arrived` or `left`) is a stop marker: it ends the segment before it and
    is never a vertex, so it adds no distance, duration or speed (iOS places it at its estimate of
    the place, which can lie hundreds of metres from the route)."""
    deleted = {}
    for _, t, source in deleted_keys:
        deleted.setdefault(source, []).append(t)
    segs, current, prev = [], [], None
    for p in displayed(day_points):
        if p["event"] is not None:
            if current:
                segs.append(current)
            current, prev = [], None
            continue
        new = (
            prev is None
            or p["break_before"]
            or epoch_ms(p) - epoch_ms(prev) > SEGMENT_GAP_S * 1000
            or p["source"] != prev["source"]
            or is_jump(prev, p)
            or any(epoch_ms(prev) < t < epoch_ms(p) for t in deleted.get(p["source"], ()))
            or purged_between(prev, p, runs)
        )
        if new and current:
            segs.append(current)
            current = []
        current.append(p)
        prev = p
    if current:
        segs.append(current)
    return segs


def segment_distance(seg):
    return sum(haversine_m(a, b) for a, b in zip(seg, seg[1:]))


def segment_duration_ms(seg):
    return epoch_ms(seg[-1]) - epoch_ms(seg[0])


def round_half_up(x, places):
    q = 10 ** places
    return math.floor(x * q + 0.5) / q


def day_summary(day, day_points):
    segs = segments(day_points)
    speeds = [p["speed"] for s in segs for p in s if 0 <= p["speed"] <= MAX_PLAUSIBLE_SPEED_MPS]
    return {
        "date": day,
        "distance_m": round_half_up(sum(segment_distance(s) for s in segs), 1),
        "duration_s": sum(segment_duration_ms(s) for s in segs) // 1000,
        "max_speed_mps": round_half_up(max(speeds), 2) if speeds else None,
        "point_count": len(day_points),
    }


# ---------------------------------------------------------------- simplification

def window_xy(seg, lo, hi):
    """{index: (x, y)}, the planar metres a Douglas-Peucker step measures seg[lo..hi] in: equirectangular around
    seg[lo], east-west metres scaled at the stretch's smallest absolute latitude moved
    MAX_CIRCLE_RADIUS_M towards the equator; the centre of a circle the stretch can enter is no
    closer to the equator than that, so no distance is shorter than around such a circle
    (interface 3 rule 6)."""
    lats = [p["lat"] for p in seg[lo:hi + 1]]
    south, north = min(lats), max(lats)
    nearest = 0.0 if south <= 0.0 <= north else math.radians(min(abs(south), abs(north)))
    x_scale = EARTH_RADIUS_M * math.cos(max(0.0, nearest - MAX_CIRCLE_RADIUS_M / EARTH_RADIUS_M))
    o = seg[lo]
    xy, lon = {}, o["lon"]
    # Each point is placed the short way from the one before.
    for i in range(lo, hi + 1):
        lon = unwrapped(seg[i]["lon"], lon)
        xy[i] = (math.radians(lon - o["lon"]) * x_scale, math.radians(seg[i]["lat"] - o["lat"]) * EARTH_RADIUS_M)
    return xy


def turn_at(a, p, b):
    """The turn, radians, of the path a-p-b at p; zero when a leg has no length."""
    u, v = (p[0] - a[0], p[1] - a[1]), (b[0] - p[0], b[1] - p[1])
    lu, lv = math.hypot(*u), math.hypot(*v)
    if lu == 0 or lv == 0:
        return 0.0
    return math.acos(max(-1.0, min(1.0, (u[0] * v[0] + u[1] * v[1]) / (lu * lv))))


def _dp(seg, lo, hi, tol, keep_idx, max_hop=MAX_CHORD_M, max_turn=math.pi):
    """Douglas-Peucker over seg[lo..hi]; first index wins a tie; adds kept indices. Below the tolerance the
    farthest of the points at least CURVE_GUARD_FLOOR of it off the chord where the path turns by more than
    max_turn (radians) still splits (every such point qualifies, not only the farthest point), and otherwise the
    middle point does when the chord is longer than MAX_CHORD_M or max_hop."""
    if hi - lo < 2:
        return
    xy = window_xy(seg, lo, hi)
    a, b = xy[lo], xy[hi]
    best, best_i = -1.0, None
    corner, corner_i = -1.0, None
    for i in range(lo + 1, hi):
        d = point_segment_distance(xy[i], a, b)
        if d > best:
            best, best_i = d, i
        if d > corner and d > tol * CURVE_GUARD_FLOOR and turn_at(a, xy[i], b) > max_turn:
            corner, corner_i = d, i
    if best <= tol:
        if corner_i is not None:
            best_i = corner_i
        else:
            # A chord the tiles would not draw, or longer than the level's hop, splits at the stretch's middle point.
            chord = haversine_m(seg[lo], seg[hi])
            best_i = (lo + hi) // 2 if chord > MAX_CHORD_M or chord > max_hop else None
    if best_i is not None:
        keep_idx.add(best_i)
        _dp(seg, lo, best_i, tol, keep_idx, max_hop, max_turn)
        _dp(seg, best_i, hi, tol, keep_idx, max_hop, max_turn)


def simplify(seg, level):
    """Interface 3 simplification of one segment at `level`, with that level's hop cap and curve guard (M6);
    returns the kept points in order."""
    if len(seg) <= 2:
        return list(seg)
    forced = {0, len(seg) - 1} | {i for i, p in enumerate(seg) if p["keep"] or i % MAX_STRETCH_POINTS == 0}
    # Both ends of a raw edge across the antimeridian: tiles never draw that edge, so these are
    # where each approach ends on the map.
    for i in range(len(seg) - 1):
        if abs(seg[i + 1]["lon"] - seg[i]["lon"]) > 180:
            forced |= {i, i + 1}
    forced = sorted(forced)
    kept = set(forced)
    max_turn = math.radians(MAX_DROPPED_TURN_DEG[level])
    for lo, hi in zip(forced, forced[1:]):
        _dp(seg, lo, hi, TOLERANCES_M[level], kept, MAX_HOP_M[level], max_turn)
    return [seg[i] for i in sorted(kept)]


def line_properties(seg, visits):
    duration = segment_duration_ms(seg) / 1000
    mean = round_half_up(segment_distance(seg) / duration, 2) if duration > 0 else None
    return {"source": seg[0]["source"], "mean_speed_mps": mean, "visits": visits}


def visits_for(seg, all_days):
    """Distinct days with a displayed point within VISIT_RADIUS_M of the line's start and of its end."""
    start, end = seg[0], seg[-1]
    count = 0
    for day_points in all_days.values():
        shown = displayed(day_points)
        if any(haversine_m(start, p) <= VISIT_RADIUS_M for p in shown) and any(
            haversine_m(end, p) <= VISIT_RADIUS_M for p in shown
        ):
            count += 1
    return count


def day_track(day, day_points, level, all_days):
    coords, lines = [], []
    for seg in segments(day_points):
        if len(seg) < 2:
            continue
        coords.append([[p["lon"], p["lat"]] for p in simplify(seg, level)])
        lines.append(line_properties(seg, visits_for(seg, all_days)))
    if not coords:
        return None
    return {
        "type": "Feature",
        "geometry": {"type": "MultiLineString", "coordinates": coords},
        "properties": {"date": day, "lines": lines},
    }


def by_day(points):
    days = {}
    for p in sorted(points, key=sort_key):
        days.setdefault(day_key(p), []).append(p)
    return days
