# Trackex hub API v1 and device payloads

Frozen contract for interfaces 1 to 8 (hub API, payloads, pairing and device tokens). Interface 9 (the Swift seams) is in `docs/api/swift-seams.md`. A change to the contract updates the schemas, the fixtures, `tools/contract/reference.py` and the Swift `Contract` values together; `tools/contract/check.py` validates every fixture against its schema.

[Hub restore recovery](restore-recovery.md) specifies the additions to history, deletion and pairing that a hub with a `[recovery]` section serves. The interfaces below describe the v1 protocol that every hub serves.

Machine-readable parts:
- `docs/api/schemas/*.schema.json`: one JSON Schema (draft 2020-12 subset) per body; `defs.schema.json` holds shared definitions and is not a body.
- `fixtures/<area>/valid/<schema>--<case>.json` validates against `<schema>`; `fixtures/<area>/invalid/<schema>--<case>.json` must fail it. Areas: `overland` (ingest batches), `watch` (interface 7 payloads), `history` (the hand-computed day), `hub` (the other bodies).
- `python3 tools/contract/check.py` validates every fixture; `python3 -m unittest discover -s tools/contract` tests the checker and the fixture semantics.
- `tools/contract/reference.py` is the reference arithmetic for interfaces 3 to 5 (not the hub); `tools/contract/make_history.py` builds `fixtures/history/` from its scenario and `--check` proves the files still match.

## Constants

| Name | Value | Use |
|---|---|---|
| Level 0 tolerance | 2 m | `GET /v1/tracks?level=0` |
| Level 1 tolerance | 8 m | `level=1` |
| Level 2 tolerance | 25 m | `level=2` |
| Level 3 tolerance | 60 m | `level=3` |
| `KEEP_MARGIN_M` | 60 m (the level 3 tolerance) | `keep` flag, interfaces 3 and 5 |
| Segment gap | 600 s | interface 3 |
| Source overlap gap | 120 s | interface 3 |
| `VISIT_RADIUS_M` | 50 m | `visits` per line, interface 4 |
| Coarse level hop cap | 1000 m (level 1), 2000 m (level 2), 4000 m (levels 0 and 3) | interface 3 rule 6 |
| Coarse level curve guard | a turn over 60 degrees at any point at least half the tolerance off its chord; the farthest such point stays (levels 1 to 3) | interface 3 rule 6 |
| Body read deadline | 15 s without a new byte, 120 s in all | every request body; 408 `request_timeout` |
| Rim tolerance | 0.1 m | a line closer than this to a rim still counts as outside (coordinate rounding) |
| Earth radius | 6 371 008.8 m | haversine and the local projection |
| Ingest batch | at most 1000 features | interface 2 |
| Watch batch | at most 500 points | interface 7 |
| Circle radius | 10 m to 5000 m | zones and delete-area |

The Swift values are `Contract` in `Sources/TrackexCore/Seams/Contract.swift`; the Python values are at the top of `tools/contract/reference.py`.

## General rules
- Transport: HTTPS only, self-signed leaf certificate pinned by SHA-256 of its DER (interface 6); the hub refuses to bind a public address (loopback and private addresses only) and, in LAN mode, closes connections from public source addresses (see interface 6).
- Bodies are UTF-8 JSON (`Content-Type: application/json`). Request bodies above 4 MiB are refused with 413 `payload_too_large`, and a body of which no new byte arrives for 15 s, or that is not complete after 120 s, with 408 `request_timeout` (a device retries 408), so a slow link that keeps delivering is not cut off. Duplicate member names and `NaN`/`Infinity` make a body invalid.
- Every `/v1/` route except `POST /v1/pair` needs `Authorization: Bearer <token>`; a missing, wrong, expired or revoked bearer is 401 `unauthorized` on every such route, whatever else is wrong with the request.
- Every non-2xx JSON reply uses the error envelope (`error.schema.json`): `{"error":{"code":"<[a-z_]{1,64}>","message":"<text>"}}`. 304 and 204 have no body.
- Operational log (stderr, so the service journal): one line per `/v1/` request with method, route template, status, error code, duration in ms and the first 8 characters of the device id; one `ingest` line per accepted batch with received, added, dropped_deleted and duplicate counts; one line per deletion with the number removed. The method is logged as a fixed label (GET, POST, DELETE and the other registered methods), and OTHER for any extension method, so caller text never reaches the log. Bodies, coordinates, circles, bearers and invitation codes are never logged.
- Timestamps: ISO 8601. Hub replies and device payloads use UTC with `Z` and at most millisecond precision (`2026-06-14T07:00:00Z`, `2026-06-14T07:00:00.250Z`); Overland input may carry any offset (`+01:00`, `+0100`, `Z`). An instant outside years 0000 to 9999 UTC (before `0000-01-01T00:00:00Z` or after `9999-12-31T23:59:59.999Z`, also when its local year with the offset lies inside them) is refused as `invalid_body` (`reference.instant_in_range`).
- Dates are local calendar dates `YYYY-MM-DD`. A point's day is the date of `timestamp + utc_offset_min`.
- Coordinates are WGS84 degrees; GeoJSON order is `[lon, lat]`.

### Geometry definitions
- Distance between two points: haversine with the Earth radius above.
- Local projection: equirectangular around an origin: `x = R * cos(lat0) * (lon - lon0)`, `y = R * (lat - lat0)` (radians). Point-to-edge and chord distances are planar in this projection; for a circle the origin is the circle centre; simplification uses the projection of interface 3 rule 6. Longitude runs the short way round: a point's `lon` is taken within 180 degrees of `lon0`, and a raw edge's second end within 180 degrees of its first, the pair then moved together by whole turns so that its midpoint lies within 180 degrees of `lon0`, so an edge measures the same whichever end comes first (`reference.edge_circle_gap`).
- The projection rules hold for latitudes up to 85 degrees north or south, the limit of what the map can show; purges and zones nearer the poles are out of scope.
- Rim points on an edge across the antimeridian are interpolated in that projection and their longitude brought back into -180 to 180.
- Gap between a point or raw edge and a circle: the planar distance from the circle centre to the point or closed segment, minus the radius. A raw edge "crosses" a circle when its gap is negative; a point is "inside" when its gap is negative. A zone or purged area that reaches over the antimeridian therefore holds the fixes on both sides of it, on the phone and on the hub, for tracking, clipping, purging and drawing (#90).

## Interface 1: Point

Schema `point.schema.json` (the JSON form used in day detail and watch batches; every member is required):

| Member | Type | Meaning |
|---|---|---|
| `timestamp` | UTC date-time | the fix time |
| `utc_offset_min` | integer -840..840 | the device's UTC offset at `timestamp` |
| `lat`, `lon` | number | WGS84 degrees |
| `altitude` | number or null | metres; null when unknown |
| `horizontal_accuracy` | number >= -1 | metres; -1 means unknown |
| `speed` | number >= -1 | m/s; negative means unknown |
| `course` | number -1..<360 | degrees from true north; -1 means unknown |
| `source` | `phone`, `watch`, `health`, `gpx`, `timeline`, `overland` | origin |
| `event` | null, `arrived`, `left` | stop marker |
| `synthetic` | boolean | zone-edge point made by `ZoneFiltering` |
| `break_before` | boolean | no line from the previous point; in a day detail reply also true where a deleted key of the source lies between the point and the previous point of that source on that day in reply order, across pages, or where a purged run breaks their edge (interface 3 rule 3) |
| `keep` | boolean | simplification keeps it as a vertex |

```json
{"timestamp":"2026-06-14T07:02:50Z","utc_offset_min":60,"lat":50.0,"lon":10.0118923,"altitude":200.0,
 "horizontal_accuracy":5.0,"speed":5.0,"course":90.0,"source":"phone","event":null,
 "synthetic":true,"break_before":false,"keep":true}
```

A synthetic rim point takes its position on the rim of the circle the raw edge crosses, its timestamp interpolated along the raw edge by length, and every other numeric field from the edge's outside raw point.

## Interface 2: Ingest

`POST /v1/ingest/overland`, bearer, body `overland-batch.schema.json`:

```json
{"locations":[
  {"type":"Feature","geometry":{"type":"Point","coordinates":[10.0112,50.0]},
   "properties":{"timestamp":"2026-06-15T09:00:20+01:00","speed":5.0,"horizontal_accuracy":5.0,"altitude":200.0,
                 "course":90.0,"device_id":"fixture-phone","trackex_source":"phone","trackex_keep":true}},
  {"type":"Feature","geometry":{"type":"Point","coordinates":[10.0161,50.0]},
   "properties":{"timestamp":"2026-06-15T09:01:30+01:00","speed":5.0,"horizontal_accuracy":5.0,"altitude":200.0,
                 "course":90.0,"device_id":"fixture-phone","trackex_source":"phone",
                 "trackex_synthetic":true,"trackex_break":true,"trackex_keep":true}}]}
```

Reply 200 with exactly `{"result":"ok"}` (`ingest-ok.schema.json`).

Mapping to interface 1:

| Overland | Point | When missing |
|---|---|---|
| `geometry.coordinates[0]`, `[1]` | `lon`, `lat` (a third element is ignored) | invalid |
| `properties.timestamp` | `timestamp` (UTC instant, truncated to milliseconds) and `utc_offset_min` (from the offset; `Z` is 0) | invalid |
| `speed` | `speed` (negative stored as -1) | -1 |
| `horizontal_accuracy` | `horizontal_accuracy` (negative stored as -1) | -1 |
| `altitude` | `altitude` | null |
| `course` | `course` (negative stored as -1) | -1 |
| `device_id` | idempotency key part, stored with the point (`import` for import sources) | `""` |
| `trackex_source` | `source` | `overland` |
| `trackex_event` | `event` | null |
| `trackex_synthetic`, `trackex_break`, `trackex_keep` | `synthetic`, `break_before`, `keep` | false |
| `trackex_import_run` (string matching `^[A-Za-z0-9-]{1,64}$`; the phone sends the import run's id, upper-case UUID) | `import_run`, stored per row for `health`, `gpx` and `timeline` points only; ignored (stored NULL) for `phone`, `watch` and `overland`; a first write wins and a duplicate never changes it | null |

Rules:
- Unknown properties, unknown Feature members and unknown top-level members (Overland's `current`, `trip`) are ignored.
- The phone sends its install identifier (a UUID persisted at first launch, independent of pairing) as `device_id` for `phone` points, the watch's `install_id` of the batch a `watch` point arrived in (interface 7, so a phone reinstall cannot store a retransmitted watch batch twice), and the literal `import` for `health`, `gpx` and `timeline` points. A `watch` point stored by an earlier phone build has no recorded watch install and goes out under the phone install, as it did. A `device_id` is an idempotency key part only, never a paired device (pairing ids are the hub's own, interface 6). The hub stores and keys every `health`, `gpx` and `timeline` point under `import`, whatever `device_id` it carries, so a re-import after a reinstall repeats its keys; the source keeps the three import sources apart.
- Validation is all or nothing: a batch with no `locations`, an empty or over-long `locations` array (more than 1000 is 400 `too_many_features`), a coordinate out of range, a timestamp that is not an ISO 8601 date-time with an offset, an impossible date, an instant outside years 0000 to 9999 UTC, an unknown `trackex_source` or `trackex_event`, a flag that is not a boolean, a numeric property that is not a number or a `trackex_import_run` that is not a string of that pattern is 400 `invalid_body` and stores nothing.
- Idempotency key: (`device_id`, `timestamp` as a UTC instant in milliseconds, `source`). A feature whose key is already stored is ignored (the first write wins; nothing is updated), except that a feature with `trackex_break` sets `break_before` on the stored point, so a copy carrying a break never leaves a line across a deleted area; a repeated batch therefore changes nothing. Migration 4 merges copies of an import key the same way: the first write is kept, with `break_before` and `keep` if any copy had them; when the copies disagree on position or local day, the kept copy and the next point of its source on each local day within three days also get `break_before`, since their new edges were never checked against an earlier deleted circle. Within one batch the first feature with a key wins, with the same exception.
- A feature whose key is in the deleted keys (interface 5) is dropped.
- After storing, the hub rebuilds the geometry of every affected day.
- `POST /v1/ingest/watch-gaps` takes the same batch plus `watch_privacy_gaps` (`watch-gap-batch.schema.json`): coordinate-free markers (`device_id` of a Watch install, `after_ms` the UTC millisecond of a Watch fix left out on purpose), each needing a later Watch point of that install in the batch. `/v1/ingest/overland` refuses a batch carrying markers. A marker breaks the edge to the first later Watch point of its install, whatever local day that point falls on, and also the edge from the install's previous Watch point of the same local day to its next one there (within 52 hours), so with mixed UTC offsets neither day draws across the left-out fix (`reference.watch_gap_breaks`). The break is derived whenever geometry is built, never stored on a point, so it follows a nearer successor that arrives later.

Fixtures: `fixtures/overland/valid/` holds the Overland iOS sample (`overland-ios-sample`, a stand-in in Overland's documented format), zone-edge and break points, keep points with `arrived` and `left`, a minimal batch with unknown members (its points default to source `overland`), watch, Health and file sources, and exactly 1000 features; `fixtures/overland/invalid/` holds one file per rejection above, including 1001 features and a duplicate member name. The hub conformance test replays every valid file twice and every invalid file once.

## Interface 3: Route segments and simplification

One rule serves storage, hub geometry, simplification and rendering.

1. Displayed points. Within a local day, a point is hidden when a point of a higher-priority source lies within 120 s of it. Priority: `phone`, `watch`, `health`, then files (`gpx` and `timeline`, equal rank), then `overland`. Hidden points stay stored, appear in day detail and count in `point_count`.
2. Order: by timestamp, then source priority, then `device_id`.
3. Segments. A segment of displayed points ends before a point with `break_before`, at a visit point (`event` `arrived` or `left`), where consecutive points are more than 600 s apart, where the source changes, between two consecutive points of one source when a deleted key of that source lies strictly between their timestamps (derived whenever geometry, a day summary or a day detail reply is built, never stored, so it holds whatever order points arrive in), between two consecutive points a purged run breaks: one of the run's install whose timestamps touch or span it, or one of another install whose edge holds a boundary of it (interface 5 delete-area; also in a day detail reply), and before a Watch point a Watch privacy gap breaks (interface 2); these last two are derived whenever geometry or a day summary is built, never stored, and hold whatever order points arrive in. Segments never cross a local day boundary. A segment of one point has no line. A visit point is a stop marker, never part of a segment: iOS places it at its estimate of the place, which can lie hundreds of metres from the route, so it adds no vertex, distance, duration or speed, but it still counts in `point_count`.
4. Neighbours. For `keep` and for interface 5, a point's neighbours are the previous and next point of the same source in the order of rule 2 (hidden or not).
5. `keep`. A point is `keep` when it, or its raw edge to either neighbour, has a gap of at most `KEEP_MARGIN_M` to a zone circle (set by `ZoneFiltering` on the device) or to a deleted circle (set by delete-area on the hub). The flag is stored per point, so every rebuild keeps it.
6. Simplification, per segment and level. Each Douglas-Peucker step projects its stretch of the segment around the stretch's first point. For `cos(lat0)` it takes the smallest absolute latitude in the stretch, `l` (0 when the stretch crosses the equator), and moves it 5000 m towards the equator, stopping at the equator: `lat0 = max(0, l - 5000 m / R)`. The centre of a circle the stretch can enter is no closer to the equator than that bound, and projections differ only in their east-west scale, so no simplification distance is shorter than the same distance around such a circle (`reference.window_xy`). The forced vertices are both endpoints, every `keep` point, both ends of a raw edge across the antimeridian (stored longitudes more than 180 degrees apart: tiles never draw that edge, so each approach keeps its last vertex) and every point whose index in the segment is a multiple of 256 (`MAX_STRETCH_POINTS`, which bounds the work of a dense day whose splits each take off one point); between each pair of consecutive forced vertices run Douglas-Peucker with point-to-segment distance, splitting at the point of greatest distance when that distance is strictly greater than the level's tolerance (the lowest index wins a tie), otherwise, on levels 1 to 3, at the point of greatest distance among those at least half the tolerance off the chord where the path from the chord's first end through the point to the chord's last end turns by more than 60 degrees (every such point qualifies, not only the farthest point; the lowest index wins a tie) (the curve guard: a coarse level keeps a junction or hairpin, while GPS jitter closer than half the tolerance is still dropped), and otherwise, when the chord's haversine length is over 4000 m (`MAX_CHORD_M`) or over the level's hop cap (1000 m at level 1, 2000 m at level 2), at the middle point of the stretch (index `(lo + hi) / 2`, rounded down), so a continuous route never becomes a chord the tiles do not draw and a coarse level keeps a vertex along a long gentle curve. The guards only keep more vertices; every dropped point still lies within the tolerance (`reference.simplify`). The cap applies to chords that replace raw edges only: a raw edge kept as it is, of any length, is drawn or left out by the tile rules alone (5 km in the tile renderer's own length measure). The output is the forced and split vertices in their original order: a subset of the segment's points, never a join of two segments.
7. Guarantee. Every raw point between two output vertices lies within the tolerance of their chord, also measured around any circle the chord can enter, so every chord point lies within the tolerance of a raw edge it replaces. Drawn raw edges that are not `keep` edges have a gap above `KEEP_MARGIN_M`, which is at least every tolerance, so no simplified line enters a zone or deleted circle at any level (beyond the 0.1 m rim tolerance).

## Interface 4: History

Additive, optional header on a successful `days`, day detail and `tracks` read (also a 304) and on a successful day or area delete: `Trackex-Store-Mark: <instance>.<deletions>`. `instance` is 32 hex characters made once with the database; `deletions` counts keys recorded in `deleted_keys` and never falls while that database lives. A client that saw a different instance or a lower count knows the database was replaced by an older copy. A hub without it, and a managed hub, send none; a client then changes nothing.

All three routes: bearer, `GET`, strong `ETag` on every 200 reply, `If-None-Match` with the current tag gives 304 with no body. Opaque `cursor`: pass the reply's `cursor` back unchanged with the same other parameters for the next page; `null` means the last page; a cursor from another query or a malformed one is 400 `invalid_cursor`. Malformed parameters are 400 `invalid_query`.

### `GET /v1/days?from=<date>&to=<date>`

Inclusive range, `from <= to`, any span (`0001-01-01` to `9999-12-31` reads the whole history; hubs before B13 allowed at most 3660 days); at most 366 days per page, ascending. Only days with at least one stored point appear. Reply `days.schema.json`:

```json
{"days":[{"date":"2026-06-14","distance_m":4015.4,"duration_s":800,"max_speed_mps":5.39,"point_count":51}],"cursor":null}
```

- `distance_m`: sum of haversine distances between consecutive points of every segment (full resolution, displayed points), rounded half up to 0.1 m. Consumers compare within 0.1 m.
- `duration_s`: sum over segments of last minus first timestamp, in milliseconds, divided by 1000 and floored.
- `max_speed_mps`: the highest known speed of a displayed point, rounded half up to 0.01; null when none is known. A point speed above 340 m/s is implausible and counts as unknown here (the phone applies the same number); stored points are never rewritten.
- `point_count`: every stored point of the day, all sources, hidden ones included.

### `GET /v1/days/{date}`

Full-resolution points of every source with their flags, in the order of interface 3 rule 2, at most 5000 per page. Reply `day-detail.schema.json`; an unknown or empty day is 200 with no points. Points carry no `device_id`. A cursor issued before the day's points changed (an upload or a deletion between pages) is 400 `invalid_cursor`: start again from the first page.

```json
{"date":"2026-06-14","points":[{"timestamp":"2026-06-14T07:00:00Z","utc_offset_min":60,"lat":50.0,"lon":10.0,
  "altitude":200.0,"horizontal_accuracy":5.0,"speed":5.0,"course":90.0,"source":"phone","event":null,
  "synthetic":false,"break_before":false,"keep":false}],"cursor":null}
```

### `GET /v1/tracks?period=all|year|month|day&at=<prefix>&level=0..3`

`at` is absent for `all` and `YYYY`, `YYYY-MM` or `YYYY-MM-DD` for `year`, `month` and `day`. Reply `tracks.schema.json`: a GeoJSON FeatureCollection with one Feature per day that has a line (ascending), whose geometry is a MultiLineString with one line per segment of two or more points, simplified at `level`, and whose `properties.lines[i]` describes `coordinates[i]`:

- `source`: the segment's source.
- `mean_speed_mps`: segment distance divided by segment duration, rounded half up to 0.01; null for a zero duration.
- `visits`: the number of distinct days, over all stored history, with a displayed point within `VISIT_RADIUS_M` of the line's first vertex and a displayed point within `VISIT_RADIUS_M` of its last vertex; at least 1. Brightness grows with it.

A page holds whole days and at most 50 000 vertices (always at least one day). The all-time level 3 reply, summed over every page, stays within the vertex budget M02 tests.

A read builds the geometry of cold days (cleared by an ingest, a deletion or a migration) only within a budget of 100 000 points per request, counted over the cold days it builds; a cold day that does not fit (always one of more than 100 000 points) is left out. Such a reply is partial: `200` with the days it could read, no `ETag` and `Cache-Control: no-store`, and the background warmer is woken to build the rest. The client may draw it but must not keep it as final, and reads again later; a client that ignores the missing `ETag` simply gets no 304 for it. With every day warm, or cold days within the budget, the reply is complete and tagged as before.

The index behind `visits` is kept in memory. After a start, or after an upload or import that changed days holding more than 100 000 points in all, the hub reads those days in the background, and until it has, a `tracks` reply is partial in the same way: every line is there, but its `visits` is 1.

First line of `fixtures/history/valid/tracks--zone-day-level3.json` (segment A: start, the two `keep` points before zone Z and the synthetic edge point):

```json
{"type":"FeatureCollection","period":"day","at":"2026-06-14","level":3,
 "features":[{"type":"Feature","geometry":{"type":"MultiLineString","coordinates":[[[10.0,50.0],[10.0097937,50.0],[10.0111928,50.0],[10.0118923,50.0]]]},
   "properties":{"date":"2026-06-14","lines":[{"source":"phone","mean_speed_mps":5.0,"visits":1}]}}],
 "cursor":null}
```

### `GET /v1/tiles/{z}/{x}/{y}` (v1.1, additive)

One 512-pixel Web Mercator route tile of the all-time map, for zooms 2 to 16 (`x` and `y` are 0 to 2^z - 1, plain decimal); anything else is 400 `invalid_query`. Same bearer as every other `/v1/` route. Older hubs answer 404 `not_found`; nothing in the earlier replies changed.

- Built only from the cached per-day geometry that `GET /v1/tracks` serves (never from raw points), at level 3 for z2 to 7, level 2 for z8 to 10, level 1 for z11 and 12 and level 0 for z13 to 16. Tiles therefore carry the zone filtering, deletions and tombstone breaks of `tracks`, apart from the pixel rounding described below; every segment endpoint is a vertex of that geometry rounded to the tile's pixel grid, or the point where a long segment is clipped to 1024 pixels around the tile. Segments longer than 5 km are not drawn, and neither is a segment across the antimeridian (the phone's zone filter judges that raw edge the short way round, while a straight tile line would run the long way). Rounding moves an endpoint by up to half a pixel on each axis. The hub never holds zone circles, and the phone masks drawn tiles with its saved zones only. Near the rim of a confirmed area purge that matches no saved zone, a tile can therefore show up to about one pixel of that rounding (accepted).
- Reply `application/octet-stream`, payload v1, little-endian: `u32` version 1, `u32` tile count (0 or 1), then `u32` z, `u32` x, `u32` y, `u32` blob length and the blob: segments of four `i16` (x1, y1, x2, y2) in pixels of this tile, sorted and without duplicates, at most 65 536 (the same segments as payload v2, below, built and thinned as described there; a segment walked both ways is one segment). Endpoints can lie outside 0 to 512 where a segment leaves the tile; the client clips. A tile with nothing in it is the 8 bytes `01 00 00 00 00 00 00 00`.
- Payload v2 (additive): `GET /v1/tiles/{z}/{x}/{y}?v=2`. No query or `?v=1` is payload v1 as above, unchanged for older clients; any other query is 400 `invalid_query`. An older hub ignores the query and answers v1, which the phone also reads. Little-endian: `u32` version 2, `u32` tile count (0 or 1), then `u32` z, `u32` x, `u32` y, `u32` day count and that many local days as 10 ASCII bytes `YYYY-MM-DD` (newest first, only days a segment refers to, at most 65 535), `u32` segment count and per segment 12 bytes: the four `i16` of v1 (same segments, same order), `u16` index into the day list (`FFFF`: no day), `u8` speed bin and `u8` weight. The speed bin is a fine log-speed bin of the line's `mean_speed_mps`, not a colour: `floor(16 * log2(v / 0.25))` clamped to 0 to 239 (0 holds everything up to 0.25 m/s, each bin is about 4.4 percent wide), `FF` when the line has no mean speed; the phone reads bin `b` back as `0.25 * 2^((b + 0.5) / 16)` m/s and maps that to its own speed scale, so a change of band edges or colours never touches the hub. Both sides test the same speed-to-bin table. The weight is how many times the segment was drawn (its visits), 1 to 255, saturating; 0 is malformed. A segment drawn by several days, or walked in both directions, is listed once, in the direction it was first drawn, with its draws in both directions counted in the weight; it carries the newest day that drew it and that day's speed bin. An empty v2 tile is `02 00 00 00 00 00 00 00`. Building a tile: a vertex in the same pixel as the last drawn vertex of its line is skipped, so a run of sub-pixel steps draws once it has moved a pixel (overview zooms keep slow routes); the touching days are read in bit-reversed order from the newest (newest, then spread evenly over every age), so a build that reaches its work budget (4 000 000 draws, or 8 000 000 units of work counting each projected vertex and each tile an edge's walk visits, whichever comes first) still samples the whole history and is final; a tile with more than 16 384 distinct segments keeps the heaviest (by weight, then a fixed hash of the segment), thinned by weight, never by age; up to 262 144 distinct segments are held while building, so the heaviest are chosen from a wide sample. 16 384 segments is about 100 ms of drawing on the 20M bench (docs/perf/v11-bench.md). The validator includes a builder revision, so a change of these rules makes every stored tile and cached tag stale. The hub stores v2 and serves v1 as its segments alone. The `ETag` covers the version, so a v1 tag never matches a v2 request or the reverse.
- Strong `ETag`: a hash of the tile key, the payload version and every (day, generation) with a point box touching the tile (an R*Tree kept at write time: one box per day and 1/8-degree cell of its points, widened by the 5 km longest drawn segment, so a tile counts only the days with a track near it; points 85.1 degrees or more from the equator have no box, as segments wholly beyond the map's 85.05-degree edge are not drawn). `If-None-Match` with it gives 304 without building anything. Any ingest, deletion or tombstone of a day raises its generation and drops every stored tile the day touched; a tombstone also does so for every local day, of any UTC offset, holding points of its source on both sides of it. The tile is built again on its next read.
- A tile read never builds day geometry. After an ingest, a deletion or a migration (the hub starting) a background warmer rebuilds every day whose geometry is missing, newest first, in short steps between requests. It starts within a minute of the change, once uploads have paused for a few seconds, and at once when a tile, summary or `tracks` read meets a cold day. While a day the tile reaches is still cold, the reply is `200` with the tile drawn from the warm days only, no `ETag` and `Cache-Control: no-store`: the client may draw it but must not keep it as the final tile, and reads it again later while the hub warms. With every day warm the reply is final, tagged and stored as above, unless it is empty: a tile that draws nothing is not stored and is built again on each unconditional read (a tile with no day near it costs no build). The hub keeps at most 20 000 stored tiles and 64 MiB of their payload, removing the tiles stored longest ago first; a removed tile is built again, under the same tag, on its next read. A matching `If-None-Match` is still 304 while days are cold (the tag only changes with a day's generation).

### `GET /v1/tiles/summary` (v1.1, additive)

What a client drawing the all-time map from tiles needs instead of the whole-history `tracks` read. Bearer required; any query is 400 `invalid_query`. A hub without it answers 404, and the phone then reads `tracks` level 3 as before. JSON with a strong `ETag` and `If-None-Match` support (a match is 304):

```
{"revision":"<32 hex>","deletions":<n>,"days":{"first":"YYYY-MM-DD","span":<n>,"bits":"<base64>"}|null,"day_count":<n>,"vertices":<n>,"points":<n>,"cold":<n>,"bounds":{"west":<deg>,"south":<deg>,"east":<deg>,"north":<deg>}|null}
```

- `ETag`: a hash of the builder revision and three hub counters (the data revision, the geometry revision and the deletion count), kept by triggers in one row (migration 8). A 304 reads that row and nothing else. The tag moves with any change of the data, of the built geometry (the warmer building a day) or a deletion.
- `revision`: a hash of the builder revision and the data revision alone. It moves whenever any tile validator can move because points changed, not when only the warmer builds geometry, so a client revalidates its cached tiles only when it changed (the phone also waits at least a minute between revalidations).
- `deletions`: the hub's deletion sequence, the number of points ever removed. It never falls, so a client that saw a lower value knows something was deleted and drops tiles it cannot vouch for.
- `days`: the listed days (days with points, less any whose level-3 geometry is built and empty, the day list a `tracks` reply gives) as a bitmap: `first` the earliest listed day, `span` the days from `first` to the last listed day inclusive, `bits` standard base64 (with padding) of `ceil(span / 8)` bytes in which day `first + i` is listed when bit `i % 8` of byte `i / 8` is set, least significant bit first. `null` (and `day_count` 0) with no listed day. A day the warmer has not built yet is listed whatever it holds, and goes again if it turns out to have no line. So a client compares the list with an earlier one, and keeps it for the next comparison, only when `cold` is 0; between two such lists a day that disappears was deleted, emptied or left without a line, and the client drops tiles cached under it. Days before 0001-01-01, which only an older hub accepted, are left out of the list and of the counts below, and out of every tile.
- `day_count`: the number of listed days. `vertices`: the level-3 vertices of the built days (a day the warmer has not built yet counts none; the phone draws from tiles at 25 000 or more). `points`: the stored points. `cold`: the days with points and no level-3 geometry yet.
- `bounds`: a box around every day's point boxes (the 1/8-degree cells kept for tiles, padded by up to 0.6 degrees), clamped to the globe; null with no points. Taken from the root node of the box index, so it costs one row however many boxes there are. Only the first fit of the map uses it.
- Cost: a 304 reads one row. A 200 reads the day index once (index only, O(days)) and one index node; it never reads the point boxes or any geometry text, and builds nothing. The body is about one sixth of a byte per day of span and never more than 1 MiB (the widest span a client can name, 0001-01-01 to 9999-12-31, is about 0.6 MB); the hub answers 500 `internal` rather than send more.

### The hand-computed day (`fixtures/history/valid/`)

Inputs: `overland-batch--zone-day.json` (53 features, uploaded once), `zones--zone-day.json` (zone Z, already applied by the phone) and `delete-area--detour-circle.json` (circle D, deleted after the upload). Expected replies after the deletion: `deleted--detour-circle.json`, `days--zone-day.json`, `day-detail--zone-day.json`, `tracks--zone-day-level0.json`, `tracks--zone-day-level3.json`. The scenario in local metres is in the docstring of `tools/contract/make_history.py`; the arithmetic:

| Segment | Points | Distance | Duration | Notes |
|---|---|---|---|---|
| A | 10 | 850.0 m | 170 s | ends at the synthetic edge point where the track enters Z |
| B | 9 | 750.0 m | 150 s | starts at the synthetic edge point with `break_before`; ends before `arrived` |
| C | 20 | 1915.4 m | 380 s | starts after `left`; detour around D with `keep` on five points |
| E1 | 3 | 200.0 m | 40 s | ends before the two points deleted inside D |
| E2 | 4 | 300.0 m | 60 s | first point has `break_before` (it followed a removed point) |
| Day | 51 stored (48 displayed, 2 of them visit markers, 3 hidden health) | 4015.4 m | 800 s | max speed 5.39 m/s on the detour edge (107.7 m in 20 s) |

Three health points overlap segment A within 120 s, so only the phone line is drawn. Without the `keep` flags, level 3 would draw C's detour as one straight chord through D; the tests in `tools/contract/test_contract.py` prove both that and that no line at level 0 or 3 enters Z or D or joins across a break.

## Interface 5: Deletion

- `DELETE /v1/days/{date}`: removes every point of that local day, all sources. Reply `{"deleted": n}` (`deleted.schema.json`); a day with no points is `{"deleted": 0}`. A plain hub also takes an optional body `{"before_ms": <integer ms>}` (`delete-day.schema.json`): only points with `ts_ms` strictly before it are removed, and the breaks of the remaining points are set as for any day deletion. An empty body is the whole day. The phone sends it only when it re-sends a confirmed deletion to a hub that sent a `Trackex-Store-Mark`; a managed hub's route does not take it (400 `invalid_body`).
- `POST /v1/points/delete-area`, body `delete-area.schema.json`: `{"lat": <deg>, "lon": <deg>, "radius_m": <10..5000>}` and optionally `"before_ms": <integer ms>`; a radius out of range is 400 `invalid_radius`. Removes every point inside the circle (negative gap), all sources and days; with `before_ms` only those with `ts_ms` strictly before it (a re-sent deletion, as for the day). The rules below then judge only edges with both ends before the cutoff, as the phone does with its own copy, so a route recorded through the area since the deletion keeps its line; a later point breaks only when it directly follows a removed one. A managed hub's body (`managed-delete-area.schema.json`) has no `before_ms`. Reply `{"deleted": n}`.
- Delete-area then sets `break_before` on every remaining point that followed a removed point in its source sequence, or whose raw edge from its predecessor crosses the circle, and sets `keep` per interface 3 rule 5 against the circle. It applies the same two rules to every edge a local day can draw: each pair of consecutive remaining points of one source on the day (visit points skipped, hidden points included) that no `break_before`, deleted key or 600 s gap keeps apart. With mixed UTC offsets such a pair need not be neighbours in source order, and a point of another source between them keeps them apart only until an import undo removes it. Such an edge that crosses the circle breaks before its later point and one within `KEEP_MARGIN_M` makes both ends `keep` (`reference.guard_drawn_edges`). The hub keeps no circle, so a point stored after the deletion that lands between two remaining points is not judged against it. It keeps instead the time span of each run of points it removed (`purged_run`: install, first and last removed timestamp; no coordinates). A run is contiguous within one source sequence: it ends at the first remaining point of that source (any install) or at the end of the source, and two removed points more than 600 s apart never share a run, so removed fixes months apart are separate one-point runs. The hub has one owner whose phone and Watch travel together, so the time window is the private thing: an edge of the run's install whose end times touch or span the run is broken, and an edge of any other install is broken when it holds a boundary of the run (it starts before the run's first timestamp or ends after its last), whenever its points arrive, so late fixes either side of a purged area are never joined across it. An edge of another install that lies inside the run stays, so a run of hours (a phone logging inside the circle) does not erase a Watch route recorded elsewhere in that window (`reference.purged_runs`, `reference.purged_between`). Each install sends one source, except `import` (three import sources) and Watch points an earlier phone build sent under the phone install, which count as the run's install. Migration 19 indexes the runs by start time. The purge clears the built lines, summary and tiles of every local day, of any install, with a point within 600 s of a new run. Migration 18 splits runs recorded by earlier builds along the stored deleted keys under this rule. Purges made before runs were recorded left none. On a managed hub the area receipt carries the runs, so a restore or replay keeps them.
- Both record the idempotency key of every deleted point (device, timestamp, source; no coordinates), so ingest never recreates it, and clear the affected days' geometry, which the background warmer builds again (`GET /v1/tiles` describes a day not built yet). The hub stores nothing about the circle.
- `POST /v1/points/delete-keys` (the undo of one import run), body `delete-keys.schema.json`: `{"source": "health"|"gpx"|"timeline", "run": "<token matching ^[A-Za-z0-9-]{1,64}$>", "timestamps": [<1..1000 UTC timestamps with upper-case T and Z, at most milliseconds>]}`, all three required; no coordinates. The body must be a JSON object (a positional array is 400) and each timestamp must match `utc_timestamp` exactly (a lower-case `t` or `z` is 400). Each named key is (`import`, timestamp, source), so the request can only reach imported points, never `phone`, `watch` or `overland` ones. In one transaction, for each key: a stored row whose `import_run` equals `run` is removed and the key is recorded in the deleted keys; a key with no stored row is recorded too (a batch still on its way is then dropped when it lands); a stored row with another token, or none (NULL, written by an older client), is left alone, its key is not recorded, and it counts as kept, so one import's undo never deletes another import's row at the same timestamp. The hub then sets `break_before` on every remaining point that followed a removed point in its source sequence and clears the cached geometry of every day that changed, found from the stored rows (the per-day counts follow); a key recorded with no stored row also clears the cached geometry and summary of every local day holding points of that source within 600 s before and after it (with mixed UTC offsets near midnight that day can differ from the previous and next point's), since interface 3 rule 3 breaks the line across it and points further apart are never joined. Reply `{"deleted": n, "kept": m}` (`delete-keys-reply.schema.json`): rows removed and named keys kept; a repeat is `{"deleted": 0, "kept": 0}` unless other rows share the keys. Anything else is 400 `invalid_body`. Fixtures: `fixtures/hub/valid/delete-keys--*.json` (the gpx fixture undoes two of the three gpx points of `overland-batch--import-sources.json`, which carry that run, and names one key not stored), `fixtures/hub/valid/delete-keys-reply--*.json` and `fixtures/hub/invalid/delete-keys--*.json`; `reference.delete_keys` is the reference.

## Interface 6: Pairing and transport

- `trackex-hub invite` prints one JSON line (`invitation.schema.json`), single use, expiring:

```json
{"hub_url":"https://10.8.0.1:8443","tls_pin":"9f2c...f0d1","code":"Q2hhbmdlTWVJbkFUZXN0MDE","expires_at":"2026-06-16T11:00:00Z"}
```

  `tls_pin` is the lowercase hex SHA-256 of the leaf certificate's DER bytes (not a public-key pin). The phone compares it on the connection that carries the code before sending the code, and on every later connection.
  `hub_url` is `https://<advertise_host>:<port>` when the config sets `advertise_host` (a host name or IP address, IPv6 in brackets), otherwise `https://<bind address>`. The invitation expires after an hour; `invite --qr` expires after 15 minutes and first draws the same line as a QR code (error correction M, half-block characters, black on white on a terminal), which is exactly what the phone's scanner reads; it refuses a terminal narrower than the code before writing any invitation. `--minutes <1..1440>` sets either lifetime. `invite --cancel` ends every unused invitation; its codes are then refused like expired ones.
- The certificate is created on first `serve` with the bind address (unless it is all interfaces) and `advertise_host` as subject alternative names, and is never replaced afterwards, because a new one changes the pin every device holds. `serve` warns and `status` reports `certificate_names_host: false` when `advertise_host` later names a host the certificate does not; pairing still works, since devices pin the certificate itself.
- Listening shapes. Without `lan` the bind address must be loopback or private (a private network such as a VPN) and every peer that reaches it is served. With `lan = true` (written by `trackex-hub init` for a public install) the bind may be all interfaces, `advertise_host` is then required, and a connection from any source outside loopback, RFC 1918, 100.64.0.0/10, IPv6 unique local and link-local addresses is closed before the TLS handshake. That stops a port forwarded from the internet only while the hub sees the real source address: with Docker bridge networking, or a router that rewrites source addresses, the peer looks private and the forwarded port does expose the hub. Away from home the phone reaches a LAN hub over Tailscale or WireGuard; there is no relay or tunnel. `init` binds the machine's own LAN address (the detected one, or `--advertise-host` when it is a private address of this machine) rather than all interfaces; it writes all interfaces only for a host name or an address the machine does not hold (IPv4 `0.0.0.0` for a name or an IPv4 address, `[::]` for an IPv6 address), and `serve` then warns. An `advertise_host` IP address must be reachable on the listener: the bind address itself, or all interfaces of the same family (dual stack is not assumed); anything else is refused at load. A trailing dot on a host name is dropped. Limit: the source filter sees only the immediate TCP peer and is defence in depth, not the boundary. Never put a TCP or HTTP proxy in front of the hub (every request would arrive from the proxy's address), and in Docker publish the port only on a private host address (`-p 192.168.1.20:8443:8443`, never `-p 8443:8443`), since bridge networking presents every client as the private gateway address.
- Files. `init` creates the config and database directories 0700 whatever the umask; the database is created 0600 and its `-wal` and `-shm` files are kept 0600. `serve` and `migrate` refuse to start when the database directory or the database is open to group or other users, naming the `chmod` that fixes it. With `backup_before_upgrade`, `pre-upgrade/` keeps the three newest snapshots.
- `POST /v1/pair`, no bearer, body `pair-request.schema.json` `{"code":"...","device_name":"My iPhone"}` (at most 4096 bytes). Reply 200 `pair-response.schema.json` `{"device_id":"<uuid>","token":"<32..128 url-safe chars>","expires_at":"<date-time>"}`. A used, expired or unknown code is 401 `invitation_invalid` and consumes nothing else. The hub stores only a hash of the token; the phone stores it in the Keychain.
  Failure back-off (pairing only, no wider rate limiting): codes are 256-bit, so the back-off only quiets a noisy caller. Every well-formed request is checked against the invitation table first, so a correct, unused invitation always pairs, and success clears its source. A failure counts against its source (the peer's exact address, IPv4-mapped IPv6 as IPv4): after 5 failures the source waits 1 s, doubling with each further failure up to 5 minutes, and a failure that arrives while it waits is 429 `too_many_attempts` with `Retry-After` in seconds instead of 401. Waits run on the monotonic clock. Malformed requests (400, 413) do not count. The table is in memory (1 024 sources, then new sources share one entry that keeps its own back-off) and a restart clears it.
- Rotation, lifetime and revocation: `POST /v1/device/rotate` (bearer, no body) replies like pair; the replaced bearer stays valid for 24 hours, and a retry with it inside that window returns the same successor; only the most recently replaced bearer has a grace window. Until somebody has presented the successor, whose reply may be lost, the replaced bearer may still rotate after those 24 hours, up to the expiry it had when it was replaced, and gets the same successor; every other route answers it 503 `rotation_pending`, which the phone retries, and the first use of the successor ends this. A bearer's expiry slides to at most 30 days from use and never beyond 180 days from pairing; when rotation cannot move it later, the reply is the current bearer with `"reason":"max_lifetime"` and the phone has to pair again. `POST /v1/device/revoke` (bearer, empty body; a body is 400 `invalid_body`) replies 204; afterwards that bearer is 401 everywhere, so a 401 on revoke means already revoked. `trackex-hub revoke <device_id>` does the same from the box.
- `GET /healthz` and `GET /readyz` need no token: 200 `{"status":"ok"}` and 200 `{"status":"ready"}` (`health.schema.json`); `/readyz` is 503 `not_ready` while the database is unavailable.

Error codes:

| Status | Code | When |
|---|---|---|
| 400 | `invalid_body` | a body fails its schema or a rule above |
| 400 | `too_many_features` | more than 1000 features |
| 400 | `invalid_query` | a missing or malformed query parameter or path date |
| 400 | `invalid_cursor` | a cursor not issued for this query, or a day detail cursor issued before that day changed |
| 400 | `invalid_radius` | delete-area radius outside 10 to 5000 m |
| 401 | `unauthorized` | missing, wrong, expired or revoked bearer |
| 401 | `invitation_invalid` | pairing code used, expired or unknown |
| 404 | `not_found` | unknown route |
| 408 | `request_timeout` | no new byte of the request body arrived for 15 s, or the body was not complete after 120 s |
| 429 | `too_many_attempts` | `POST /v1/pair` with a code that fails while its source backs off after failed attempts; see `Retry-After` |
| 413 | `payload_too_large` | body above 4 MiB |
| 500 | `internal` | anything else; retry later |
| 503 | `not_ready` | database unavailable; retry later |
| 503 | `rotation_pending` | the bearer was replaced more than 24 hours ago and its successor was never used; call `POST /v1/device/rotate` with it, then retry |

A device retries 5xx, 503, 408, 425, 429 and network failures; it never retries any other 4xx unchanged. The outbox splits a refused batch of several points in halves that keep its place in the queue (at most 32 splits per original batch, counted and never refunded, so at most 65 outcomes decide it; through the background uploader a piece may first have two refusals without its task's pin proof, the third counting as a refusal, and a decision may take a task and its in-process rescue or resend, so at most 260 answered requests carry its points) and quarantines what is still refused. A refused in-process rescue of a stale task waits for that task to report before anything behind the batch is sent. Before a local area delete, points held in batches get `break_before` where the hub's delete-area would set it, so a held batch sent again afterwards draws no line through the area.

## Interface 7: Watch and phone payloads

WatchConnectivity carries each payload as a property-list dictionary with one key, `payload`, whose value is the UTF-8 JSON of the body as `Data` (property lists cannot hold null, and one JSON body keeps the schema exact).

- Phone to watch, `updateApplicationContext`, `watch-phone-context.schema.json`, always the whole context because each update replaces the last:

```json
{"schema":1,"heartbeat_at":"2026-06-16T10:20:00Z","zones":[{"lat":50.0,"lon":10.2,"radius_m":150}],
 "mode":"a","stale_after_s":180,"config_version":7,
 "ack":{"install_id":"3f2a6c1e-8d4b-4f7a-9c2e-5b1d0a7e6f43","acked_seq":2}}
```

  `mode` is `a` (mechanism A, zero touch) or `b` (mechanism B, one press); `stale_after_s` (30 to 3600) is the heartbeat age after which the watch treats the phone as absent; `config_version` increases with every change of zones, mode or threshold; `ack` is null until the phone has committed a batch of the paired watch's current `install_id` or applied its floor. Every member is required.
- Watch to phone, `transferUserInfo`, `watch-batch.schema.json`: `{"install_id":"<uuid>","seq":<1..2^53-1>,"points":[<1..500 points, source watch>]}`. The watch ends a batch before its encoded body passes 48 KB, so a full one usually holds fewer than 500 points.
- Watch to phone, `updateApplicationContext`, `watch-context.schema.json`: schema 2 `{"schema":2,"install_id":"<uuid>","watch_state":"idle|dormant|full|zone-sleep|stopped|needs-re-arm","last_seq":<n>,"acked_seq":<n>}`, or schema 1, the same without `acked_seq`. Every member is required; `seq`, `last_seq` and `acked_seq` are at most 2^53 - 1 and the decoders refuse more, so one past an acknowledged sequence never overflows.

Rules:
- `install_id` is a UUID the watch persists at first launch. `seq` starts at 1 and is a persisted counter written before the batch is sent, never reused for that `install_id`. The watch persists every point until it is acknowledged.
- The phone commits a batch's points (through `PointSink`), their pending-upload rows, the `(install_id, seq)` record and the new `acked_seq` in one store transaction, and only then publishes the context. `acked_seq` is the highest `n` such that every batch `1..n` of that `install_id` is committed by this phone or at or below the watch's floor; after a floor-only raise it can be non-null and cover sequences this phone never stored. A later batch that arrives first is stored but does not move `acked_seq` past the gap. Only a batch this phone has a record of committing is a repeat and a no-op; a batch at or below the floor that this phone never committed (a retransmission still in flight after a store reset) is committed through the normal filtered path, since points are idempotent by key on the phone and on the hub. On every launch the phone republishes the stored `acked_seq`.
- The watch deletes batches only at or below `acked_seq` and resends unacknowledged batches that have no outstanding transfer.
- `acked_seq` (schema 2) is the watch's floor: every batch `1..acked_seq` of this `install_id` was acknowledged by a phone and deleted on the watch, so it will never be sent again; `acked_seq <= last_seq`. The watch derives it as the lowest unacknowledged `seq` minus 1, or `last_seq` when none is unacknowledged. When a phone's stored `acked_seq` for that install is lower, the phone sets it to the watch's value, then commits held batches as if the gap had closed, and publishes the context with the new `ack`. The watch sends schema 2. The phone accepts 1 and 2, and schema 1 means no floor. The phone also applies the last watch context it received again at every launch (its saved copy) and at every WatchConnectivity activation (`receivedApplicationContext`). Such a replay applies only to its own install: when the phone's current install is another one, it raises that install's stored floor but neither replaces the current install nor publishes that install's ack.
- The watch republishes its context when a phone context's `ack` is null, or for this install below the floor, at most once every 60 s. A resend triggered by a phone context happens at most once every 60 s per batch, unless that context's `ack` deleted a batch; activation and newly sealed batches are sent at once. A failed batch transfer schedules its own resend at the end of that batch's 60 s window (one pending at a time), so no batch waits for a later context, activation or flush. A flush without a phone context sends only the batches not sent since the watch app launched.
- Under mechanism A, the watch app's first run after a restart sets `needs-re-arm` and posts exactly one local notification whose tap opens the app and re-arms tracking; the phone does not alert for the watch.

Fixtures (`fixtures/watch/valid/`), in arrival order: `out-of-order-1-of-2-seq2` then context `after-seq2-only` (`acked_seq` 0); `out-of-order-2-of-2-seq1` then `after-seq1` (2); `repeated-1-of-2-seq3` then `after-repeated-seq3` (3); `repeated-2-of-2-seq3` (identical) leaves the same context. Plus a zone-edge batch, a first-launch context with `ack` null, a mode B context without zones and schema 1 and schema 2 watch contexts. The phone reset flow, in arrival order: `watch-phone-context--after-reset` (`ack` null), `watch-context--floor-3`, `watch-batch--seq4-after-floor`, then `watch-phone-context--after-floor` (`acked_seq` 4). `fixtures/watch/invalid/` covers sequence 0, 501 points, no points, a phone point, a missing or non-UUID `install_id`, a non-UTC point timestamp, an unknown point member, partial contexts, a 5 m zone, an unknown mode or state, schema 2 without `acked_seq`, a negative `acked_seq`, schema 3 and a sequence above 2^53 - 1.

## Interface 8: Phone store, outbox and deletion

The phone keeps points, outbox operations, tombstones and watch acknowledgement state in one GRDB database. The Swift side is specified in `docs/api/swift-seams.md` (`PointSink`, `Outbox`, `DeletionCoordinator`, `HistoryReading`); the wire effects are:

- A batch operation is formed from pending rows in one transaction (at most 1000 points) and sent as one interface 2 request; its points leave pending state only on exactly `{"result":"ok"}`. Resending it after a crash is safe because of the idempotency key.
- One FIFO of `batch` and `delete` operations (a delete by day, by area or of an undone import's keys): an operation is sent only after every earlier one was acknowledged or quarantined. A permanent 4xx reply to a batch of several points splits it in halves first; a refused single point, delete or unsplittable batch is quarantined with the hub's error code. Its points stay in the store, counted in Settings, never deleted. "Send again" in the Sync sheet moves quarantined batches back to the queue once, in their old place; a quarantined delete by day or area stays held with its reason, since the hub request has no time cutoff, and a quarantined import undo, which names exact keys, is queued again behind everything else. A held point whose next neighbour is already on the hub and whose edge to it (or a removed point between them) meets a later local area delete stays held with the reason `deleted_area` once that delete may have reached the hub, unless that neighbour already reached the hub with `break_before`; a hold by a delete the hub refused does not count, and a later delete judges the point again. A point a tombstone or a local area delete removed that the hub never saw leaves its next point with `break_before`; a next point already on the hub is sent again with the flag, which the hub sets on a stored key.
- A deletion removes the matching points and their rows from unsent batches with a permanent tombstone (day key or circle, `deleted_at`) in one transaction, lets a batch in flight finish, then enqueues the hub delete behind it. It is complete only when the hub replied `{"deleted": n}` after every upload handed off before it could still land; then the affected cache entries are refetched.
- Deletion ordering for uploads with an unknown outcome (#91, #114, #132). A batch's request that ended without the hub's reply (cancelled at suspension, a timeout, a background task with no reply, a background task cancelled after its in-process rescue, a transport an earlier process left) may still be committed by the hub. Such a batch keeps `landing_until_ms`, two minutes after that end, in the store; a request the hub answered (any HTTP status) or never sent (no pairing, pin mismatch) sets none. A batch an earlier build left in flight is treated as possibly sent: its window opens at the first start after the upgrade. A delete (day, area or import undo) is not sent until the latest `landing_until_ms` of the batches ahead of it in the FIFO has passed, read from the store before each dispatch, also after a relaunch; so its reply comes only after every such upload could have landed, and a reply that still arrives inside a window leaves it in flight to be sent again. Operations behind it wait meanwhile: the hub delete has no time cutoff, so one sent after newer points would remove them. Batches formed after the delete carry no point in its scope and do not hold it. Older hubs need nothing new: the second request is an ordinary, idempotent delete.
- Queued work follows the hub paired now (#210): after a new pairing, waiting points and deletes go to that hub, since the owner's deletions apply to whichever hub holds their history. The queue carries no hub identity, so pairing again, with the same hub or another, never holds or drops anything.
- `PointSink` drops any later point that matches a tombstone and is older than its `deleted_at`; `HistoryReading` applies the tombstones to every cached or fetched reply, so deleted data never shows, also offline.
- Import undo. Each GPX file and each Health run that stores points is one import run (source, created, date range, point count, a random token), and each point it stores carries the run's id; tracking points carry none. The run also records every key it stores, kept when a day or area deletion later removes the point. Its points are uploaded with the run's token as `trackex_import_run`. "Undo import" removes the run's points and their rows from unsent batches in one transaction, keeps every key the run ever stored (timestamp, source) as permanent key tombstones, and appends one `delete` operation per 1000 keys to the FIFO behind every earlier operation, so a batch in flight finishes first. Each operation sends `POST /v1/points/delete-keys` with the run token and its keys, which stay stored, so a relaunch sends the same request again; the reply's `kept` is summed per run and shown ("n points also belong to an earlier import and were kept on the hub"). The background uploader reads a batch's points again after its last suspension, under the store's write lock, and creates the upload task inside it, so a point an undo removed is never submitted and a batch it emptied is retired unsent. `PointSink` drops a point whose key an undo removed (counted as dropped by deletions), as the hub does, so importing the same file again adds nothing. Undo waits while an import runs. An import, by hand or a Health background run, starts only when the paired hub can undo it (#217): the phone sends `POST /v1/points/delete-keys` with the body `{}`, which a hub with undo refuses as 400 `invalid_body` without changing anything and a hub from before undo answers 404 `not_found` (405 is read the same way); a hub that passed is remembered by its certificate pin. No import starts while no hub is paired, since the hub paired later may have no undo. A hub without undo, or one never checked that cannot be reached, gets no import and the import screen says why in one line. Day detail sets `break_before` on a point when a key an undo removed lies strictly between it and the previous point of its source, derived after cached, fresh and pending points are merged, so an offline view never draws or counts an edge across an undo. Day detail, cached or fresh, drops points whose key an undo removed unless the hub confirmed that undo before the reply was requested (a later reply holding the key holds a point the hub kept for another import); the cache keeps them, so they show again once confirmed. Day summaries and track lines carry no keys and are not scrubbed by undone keys: the map reloads after an undo and shows the undone route from the hub or its cache until the hub has run the delete.
- The rules revision an import preview captures is a persisted counter raised by every zone write, tombstone and import undo, so a change since the preview is seen even when it was reverted.
- The zones file the Diagnostics screen exports (read by `tools/e2e/day-check.sh`) is `zones.schema.json`: `{"zones":[{"lat","lon","radius_m"}]}`.
