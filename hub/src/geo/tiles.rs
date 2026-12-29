// SPDX-License-Identifier: Apache-2.0
// Source: tesatlas-compute (hub/compute/src/raster.rs and lib.rs, generate_tile_payload_v1)
//
// Adapted for trackex: input is the cached, zone-safe day geometry (`day_geometry`, interface 3)
// in f64 instead of cleaned f32 drives; the day geometry level for the zoom replaces the RDP and
// guard tiers; one tile is built per call; a segment is clipped to a margin around the tile so its
// pixel coordinates always fit i16; a segment across the antimeridian is not drawn (a straight
// tile line would run the long way round); the per-tile budget stops accumulating at the cap.
// Projection, the tile walk, pixel rounding, duplicate weighting and the payload v1 layout are the
// donor's.

//! Route tiles: Web Mercator 512-pixel tiles of segments drawn from the per-day geometry.
//!
//! Payload v2 (little-endian, `?v=2`): `u32` format version (2), `u32` tile count (0 or 1), then
//! `u32` z, x, y, `u32` day count and that many days as 10 ASCII bytes (`YYYY-MM-DD`), newest
//! first, then `u32` segment count and per segment 12 bytes: four `i16` (x1, y1, x2, y2) as in v1,
//! `u16` index into the day list ([`NO_DAY`] when unknown), `u8` speed bin ([`speed_bin`],
//! [`NO_SPEED`] when unknown) and `u8` weight (the draws of that segment, 1 to 255, saturating).
//! The segments are v1's, in the same order; a segment drawn by several days, or walked both
//! ways, is listed once and carries the newest day that drew it and that day's speed bin. A
//! segment keeps the direction it was first drawn in. The speed bin is a fine log-speed bin, not a
//! colour band: the phone maps it to its own scale, so a change of band edges or colours never
//! touches the hub.
//!
//! Payload v1 (little-endian): `u32` format version (1), `u32` tile count (0 or 1), then per tile
//! `u32` z, `u32` x, `u32` y, `u32` blob length and the blob: segments of four `i16` (x1, y1, x2,
//! y2) in pixels of that tile, sorted, without duplicates. Endpoints may lie outside 0..512 when a
//! segment leaves the tile (within [`CLIP_MARGIN`] pixels of it); the client clips. Every endpoint
//! is a vertex of the day geometry rounded to the tile's pixel grid, except where a long segment
//! is clipped to that margin. A segment across the antimeridian is not drawn: its ends lie on
//! opposite edges of the map, so a straight tile line between them would run the long way round
//! the world, while the edge was walked, and checked by the phone's zone filter, the short way.
//!
//! Building a tile: vertices that round to the pixel of the last drawn vertex are skipped (a run
//! of sub-pixel steps still draws once it has moved a pixel, so overview zooms keep slow routes);
//! the caller feeds the touching days in [`spread_order`], so a build stopped by its work budget
//! samples the whole history. When a tile exceeds [`MAX_SEGMENTS_PER_TILE`], thinning first keeps
//! the best segment per represented day. If there are more days than slots, the newest days
//! take priority. Remaining slots go by weight, with ties broken by a fixed hash.

use std::collections::{BTreeMap, HashMap, HashSet};

use super::day::Line;

/// Payload format version 1: segments only.
pub const FORMAT_VERSION: u32 = 1;
/// Payload format version 2: segments with a day, a speed bin and a weight.
pub const FORMAT_VERSION_V2: u32 = 2;
/// The day index of a segment whose day is not in the list.
pub const NO_DAY: u16 = u16::MAX;
/// The speed bin of a segment whose line has no mean speed.
pub const NO_SPEED: u8 = u8::MAX;
/// The speed (m/s) at the top of bin 0: bin `b` holds speeds from `SPEED_BIN_BASE * 2^(b / 16)`.
pub const SPEED_BIN_BASE: f64 = 0.25;
/// Speed bins per doubling of speed: each bin is about 4.4 percent wide.
pub const SPEED_BINS_PER_DOUBLING: f64 = 16.0;
/// The highest speed bin (about 7 900 m/s); faster speeds share it.
pub const MAX_SPEED_BIN: u8 = 239;
const DAY_BYTES: usize = 10;
const SEGMENT_V2_BYTES: usize = 12;
/// Tile edge, pixels.
pub const TILE_SIZE: u32 = 512;
/// Most distinct segments in one payload: a tile with more keeps each day's best segment and then
/// the heaviest (by weight, then a fixed hash of the segment), so a dense home tile stays drawable
/// on the phone (12 bytes a segment, 192 KiB). The 20M bench drew a saturated 65 536-segment city
/// tile in about 300 ms on the Mac; a quarter of that is the 100 ms per dense tile the map is held
/// to (docs/perf/v11-bench.md).
pub const MAX_SEGMENTS_PER_TILE: usize = 16_384;
/// Most distinct segments held while building: past it a new segment is not added, while repeats
/// of held ones still count (memory bound, about 6 MiB). Kept at its earlier size when the payload
/// cap came down, so thinning still picks the heaviest from as wide a sample.
pub const MAX_DISTINCT_WHILE_BUILDING: usize = 262_144;
/// Most segment draws one build takes, repeats included (draw bound): the build stops there. The
/// days come in [`spread_order`], so what was drawn by then samples every age.
pub const MAX_DRAWS_PER_TILE: usize = 4_000_000;
/// Most work units one build takes before drawing (work bound): a vertex projected or a tile
/// visited on an edge's walk is one unit, so a dense history that draws little, its vertices in
/// one pixel or its edges outside the tile, still stops (issue #129). Twice the draw budget, so
/// a build that draws is stopped by its draws as before. A hard bound: a walk stops at the last
/// unit, in either direction, and its edge is drawn only when the walk reached the tile by then.
pub const MAX_WORK_PER_TILE: usize = 8_000_000;
/// Pixels around the tile a drawn segment is clipped to, so every coordinate fits i16.
pub const CLIP_MARGIN: f64 = 1024.0;
/// Segments longer than this are not drawn (the donor's rule; a gap, not a route).
const MAX_RENDER_SEGMENT_METERS: f64 = 5_000.0;
const WEB_MERCATOR_MAX_LATITUDE: f64 = 85.051_128_78;
const TILE_HEADER_BYTES: usize = 8;
const TILE_DIRECTORY_BYTES: usize = 16;
const SEGMENT_BYTES: usize = 8;

/// The day geometry level drawn at zoom `z`: one 512-pixel tile pixel is about 76 m at z10 and
/// 9.6 m at z13 on the equator, so the level's tolerance stays under two pixels.
pub fn level_for_zoom(z: u8) -> u8 {
    match z {
        0..=7 => 3,
        8..=10 => 2,
        11..=12 => 1,
        _ => 0,
    }
}

/// The order a build reads `n` days in, as offsets from the newest (0 is the newest, `n - 1` the
/// oldest): the bit-reversed counting order, so every prefix is spread evenly over the whole
/// history (newest, oldest half's start, the quarters, and so on).
pub fn spread_order(n: usize) -> impl Iterator<Item = usize> {
    let bits = usize::BITS - n.saturating_sub(1).leading_zeros();
    (0..(1usize << bits))
        .map(move |i| {
            if bits == 0 {
                i
            } else {
                i.reverse_bits() >> (usize::BITS - bits)
            }
        })
        .filter(move |&i| i < n)
}

/// One segment in tile pixels.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct SegmentKey {
    pub x1: i16,
    pub y1: i16,
    pub x2: i16,
    pub y2: i16,
}

impl SegmentKey {
    /// The key with its lower endpoint (by x, then y) first: the same for both directions.
    pub fn undirected(self) -> Self {
        if (self.x2, self.y2) < (self.x1, self.y1) {
            Self {
                x1: self.x2,
                y1: self.y2,
                x2: self.x1,
                y2: self.y1,
            }
        } else {
            self
        }
    }
}

/// Segment weights of one tile: how many times each segment was drawn.
pub type SegmentWeights = BTreeMap<SegmentKey, u32>;

/// The day, speed bin and weight of a segment (payload v2): the day and bin of the newest line
/// that drew it, and how many draws it took (saturating at 255 in the payload).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SegmentMeta {
    pub day: u16,
    pub speed: u8,
    pub weight: u8,
}

#[derive(Clone, Copy, Debug)]
struct Entry {
    /// The segment as first drawn: the payload's key.
    key: SegmentKey,
    weight: u32,
    day: u16,
    speed: u8,
}

/// The segments of one tile being built and the draws it took (repeats included), with the day
/// list and each segment's newest day and speed bin for payload v2.
#[derive(Debug)]
pub struct TileSegments {
    /// By [`SegmentKey::undirected`], so a segment walked both ways is one entry (M5).
    entries: HashMap<SegmentKey, Entry>,
    days: Vec<String>,
    /// The day the next lines belong to, and its index once one of its segments was drawn.
    current_day: Option<(String, Option<u16>)>,
    current_speed: u8,
    drawn: usize,
    /// Draws after which [`TileSegments::is_full`] holds.
    draw_limit: usize,
    /// Work units taken before drawing: vertices projected and tiles visited.
    work: usize,
    /// Work units after which [`TileSegments::is_full`] holds.
    work_limit: usize,
}

impl Default for TileSegments {
    fn default() -> Self {
        Self {
            entries: HashMap::new(),
            days: Vec::new(),
            current_day: None,
            current_speed: NO_SPEED,
            drawn: 0,
            draw_limit: MAX_DRAWS_PER_TILE,
            work: 0,
            work_limit: MAX_WORK_PER_TILE,
        }
    }
}

impl TileSegments {
    pub fn new() -> Self {
        Self::default()
    }

    /// A build that stops after `draw_limit` draws instead of [`MAX_DRAWS_PER_TILE`].
    pub fn with_draw_limit(draw_limit: usize) -> Self {
        Self::with_limits(draw_limit, MAX_WORK_PER_TILE)
    }

    /// A build that stops after `draw_limit` draws or `work_limit` work units.
    pub fn with_limits(draw_limit: usize, work_limit: usize) -> Self {
        Self {
            draw_limit,
            work_limit,
            ..Self::default()
        }
    }

    /// The lines added next belong to `day` (`YYYY-MM-DD`); it joins the day list when one of its
    /// segments is drawn. Days may come in any order ([`spread_order`]); a segment keeps the newest.
    pub fn begin_day(&mut self, day: &str) {
        self.current_day = Some((day.to_owned(), None));
    }

    /// The days referenced by segments, newest first, as the payload lists them.
    pub fn days(&self) -> Vec<String> {
        self.payload_parts().0
    }

    /// The day index of the current day, adding it to the list on first use.
    fn current_day_index(&mut self) -> u16 {
        let Some((day, index)) = &mut self.current_day else {
            return NO_DAY;
        };
        if let Some(i) = index {
            return *i;
        }
        let i = if day.len() == DAY_BYTES && day.is_ascii() && self.days.len() < usize::from(NO_DAY)
        {
            self.days.push(day.clone());
            u16::try_from(self.days.len() - 1).expect("below NO_DAY")
        } else {
            NO_DAY
        };
        *index = Some(i);
        i
    }

    /// The distinct segments and their weights, sorted.
    pub fn weights(&self) -> SegmentWeights {
        self.entries.values().map(|e| (e.key, e.weight)).collect()
    }

    /// Distinct segments held.
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    /// True without a segment.
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// Draws taken so far, repeats included.
    pub fn drawn(&self) -> usize {
        self.drawn
    }

    /// Work units taken so far: vertices projected and tiles visited.
    pub fn work(&self) -> usize {
        self.work
    }

    /// Whether the build reached its work budget ([`MAX_DRAWS_PER_TILE`] draws or
    /// [`MAX_WORK_PER_TILE`] work units).
    pub fn is_full(&self) -> bool {
        self.drawn >= self.draw_limit || self.work >= self.work_limit
    }

    pub fn into_weights(self) -> SegmentWeights {
        self.weights()
    }

    /// Records one draw of `key` by the current day and line.
    fn draw(&mut self, drawn: SegmentKey) {
        self.drawn += 1;
        let key = drawn.undirected();
        let speed = self.current_speed;
        if let Some(entry) = self.entries.get(&key) {
            let entry = *entry;
            let newer = match (&self.current_day, entry.day) {
                (Some((day, _)), held) if held != NO_DAY => {
                    day.as_str() > self.days[usize::from(held)].as_str()
                }
                (Some(_), _) => true,
                (None, _) => false,
            };
            let day = if newer {
                self.current_day_index()
            } else {
                entry.day
            };
            let e = self.entries.get_mut(&key).expect("held");
            e.weight = e.weight.saturating_add(1);
            if newer && day != NO_DAY {
                e.day = day;
                e.speed = speed;
            }
            return;
        }
        if self.entries.len() >= MAX_DISTINCT_WHILE_BUILDING {
            return;
        }
        let day = self.current_day_index();
        self.entries.insert(
            key,
            Entry {
                key: drawn,
                weight: 1,
                day,
                speed,
            },
        );
    }

    /// The payload's dates and up to [`MAX_SEGMENTS_PER_TILE`] segments, sorted by key. Thinning
    /// first reserves each represented day's best segment, newest days first when slots run
    /// out. The heaviest remaining segments fill any spare slots, with ties broken by a fixed hash.
    fn payload_parts(&self) -> (Vec<String>, Vec<(SegmentKey, SegmentMeta)>) {
        let mut picked: Vec<(SegmentKey, Entry)> =
            self.entries.values().map(|e| (e.key, *e)).collect();
        if picked.len() > MAX_SEGMENTS_PER_TILE {
            let order = |a: &(SegmentKey, Entry), b: &(SegmentKey, Entry)| {
                b.1.weight
                    .cmp(&a.1.weight)
                    .then_with(|| key_hash(a.0).cmp(&key_hash(b.0)))
                    .then_with(|| a.0.cmp(&b.0))
            };
            let mut best: HashMap<u16, (SegmentKey, Entry)> = HashMap::new();
            for p in picked.iter().filter(|p| p.1.day != NO_DAY) {
                let slot = best.entry(p.1.day).or_insert(*p);
                if order(p, slot).is_lt() {
                    *slot = *p;
                }
            }
            let mut kept: Vec<(SegmentKey, Entry)> = best.into_values().collect();
            if kept.len() > MAX_SEGMENTS_PER_TILE {
                kept.sort_unstable_by(|a, b| {
                    self.days[usize::from(b.1.day)].cmp(&self.days[usize::from(a.1.day)])
                });
                kept.truncate(MAX_SEGMENTS_PER_TILE);
            }
            let held: HashSet<SegmentKey> = kept.iter().map(|p| p.0).collect();
            picked.retain(|p| !held.contains(&p.0));
            let room = MAX_SEGMENTS_PER_TILE - kept.len();
            if room == 0 {
                picked.clear();
            } else if picked.len() > room {
                picked.select_nth_unstable_by(room - 1, order);
                picked.truncate(room);
            }
            picked.extend(kept);
        }
        self.reindex(picked)
    }

    fn reindex(
        &self,
        mut picked: Vec<(SegmentKey, Entry)>,
    ) -> (Vec<String>, Vec<(SegmentKey, SegmentMeta)>) {
        picked.sort_unstable_by_key(|(k, _)| *k);
        let mut used: Vec<u16> = picked
            .iter()
            .map(|(_, e)| e.day)
            .filter(|&d| d != NO_DAY)
            .collect();
        used.sort_unstable();
        used.dedup();
        used.sort_unstable_by(|a, b| self.days[usize::from(*b)].cmp(&self.days[usize::from(*a)]));
        let mut index = vec![NO_DAY; self.days.len()];
        for (new, &old) in used.iter().enumerate() {
            index[usize::from(old)] = u16::try_from(new).expect("below NO_DAY");
        }
        let days = used
            .iter()
            .map(|&d| self.days[usize::from(d)].clone())
            .collect();
        let segments = picked
            .into_iter()
            .map(|(k, e)| {
                let day = if e.day == NO_DAY {
                    NO_DAY
                } else {
                    index[usize::from(e.day)]
                };
                let weight = u8::try_from(e.weight.min(255)).expect("clamped");
                (
                    k,
                    SegmentMeta {
                        day,
                        speed: e.speed,
                        weight,
                    },
                )
            })
            .collect();
        (days, segments)
    }
}

/// A fixed mix of a segment's pixels (splitmix64), the thinning tie-break.
fn key_hash(k: SegmentKey) -> u64 {
    let packed = [k.x1, k.y1, k.x2, k.y2]
        .iter()
        .fold(0u64, |a, &v| (a << 16) | u64::from(v as u16));
    let mut z = packed.wrapping_add(0x9e37_79b9_7f4a_7c15);
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    z ^ (z >> 31)
}

#[derive(Clone, Copy)]
struct ProjectedPoint {
    lat: f64,
    lon: f64,
    nx: f64,
    ny: f64,
}

/// Normalised Web Mercator `(x, y)` of `(lat, lon)`, `None` for an invalid coordinate.
pub fn normalised(lat: f64, lon: f64) -> Option<(f64, f64)> {
    valid_coordinate(lat, lon).then(|| ((lon + 180.0) / 360.0, mercator_y(lat)))
}

/// `[min lon, min lat, max lon, max lat]` of the valid vertices of a line; `None` without one.
pub fn line_box(coordinates: &[[f64; 2]]) -> Option<[f64; 4]> {
    let mut valid = coordinates
        .iter()
        .filter(|[lon, lat]| valid_coordinate(*lat, *lon));
    let &[lon, lat] = valid.next()?;
    Some(valid.fold([lon, lat, lon, lat], |b, &[lon, lat]| {
        [b[0].min(lon), b[1].min(lat), b[2].max(lon), b[3].max(lat)]
    }))
}

/// Whether a line inside box `b` (from [`line_box`]) can draw a segment in tile `z/x/y`: the box
/// projected as [`add_lines`] projects vertices (latitude clamped at the Mercator edge) meets the
/// tile widened by two pixels, more than the one-pixel rectangle test of a segment. A segment
/// lies inside the box of its endpoints, so a line whose box misses has no segment there.
pub fn box_meets_tile(b: [f64; 4], z: u8, x: u32, y: u32) -> bool {
    let n = f64::from(1_u32 << z);
    let margin = 2.0 / (n * f64::from(TILE_SIZE));
    let (west, east) = ((b[0] + 180.0) / 360.0, (b[2] + 180.0) / 360.0);
    let (north, south) = (mercator_y(b[3]), mercator_y(b[1]));
    east >= f64::from(x) / n - margin
        && west <= f64::from(x + 1) / n + margin
        && south >= f64::from(y) / n - margin
        && north <= f64::from(y + 1) / n + margin
}

/// The speed bin of a mean speed: `floor(16 * log2(v / 0.25))` clamped to 0..=[`MAX_SPEED_BIN`]
/// (bin 0 holds everything below about 0.26 m/s), [`NO_SPEED`] when unknown, negative or NaN.
/// The phone reads a bin back as [`speed_of_bin`] and maps that to its own colour scale.
pub fn speed_bin(metres_per_second: Option<f64>) -> u8 {
    match metres_per_second {
        Some(v) if v >= 0.0 => {
            if v <= SPEED_BIN_BASE {
                return 0;
            }
            let bin = (SPEED_BINS_PER_DOUBLING * (v / SPEED_BIN_BASE).log2()).floor();
            if bin >= f64::from(MAX_SPEED_BIN) {
                MAX_SPEED_BIN
            } else {
                bin as u8
            }
        }
        _ => NO_SPEED,
    }
}

/// The speed (m/s) a bin stands for: the geometric middle of its range; `None` for [`NO_SPEED`]
/// or a bin past [`MAX_SPEED_BIN`]. Mirrored by the phone's `RouteTilePayload.speed(ofBin:)`.
pub fn speed_of_bin(bin: u8) -> Option<f64> {
    (bin <= MAX_SPEED_BIN)
        .then(|| SPEED_BIN_BASE * ((f64::from(bin) + 0.5) / SPEED_BINS_PER_DOUBLING).exp2())
}

/// Adds every segment of `lines` that crosses tile `z/x/y` to `segments`, and returns false as
/// soon as the build reached its work budget ([`TileSegments::is_full`]), without reading
/// further. A vertex in the same world pixel as the last drawn vertex of its line is skipped, so a
/// run of sub-pixel steps draws one segment once it has moved a pixel; a gap or an antimeridian
/// hop between two consecutive vertices ([`renderable_segment`]) still breaks the line.
pub fn add_lines(segments: &mut TileSegments, lines: &[Line], z: u8, x: u32, y: u32) -> bool {
    let scale = f64::from(1_u32 << z) * f64::from(TILE_SIZE);
    for line in lines {
        segments.current_speed = speed_bin(line.mean_speed_mps);
        let mut previous: Option<ProjectedPoint> = None;
        let mut anchor: Option<ProjectedPoint> = None;
        for &[lon, lat] in &line.coordinates {
            // Each vertex is work even when it draws nothing (same pixel, no join, off the tile).
            if segments.is_full() {
                return false;
            }
            segments.work += 1;
            let Some((nx, ny)) = normalised(lat, lon) else {
                previous = None;
                anchor = None;
                continue;
            };
            let point = ProjectedPoint { lat, lon, nx, ny };
            let joined = previous.is_some_and(|p| renderable_segment(p, point));
            previous = Some(point);
            let Some(start) = anchor.filter(|_| joined) else {
                anchor = Some(point);
                continue;
            };
            let pixel = |p: ProjectedPoint| ((p.nx * scale).round(), (p.ny * scale).round());
            if pixel(start) == pixel(point) {
                continue;
            }
            anchor = Some(point);
            if !add_world_segment(
                segments,
                (z, x, y),
                (start.nx * scale, start.ny * scale),
                (point.nx * scale, point.ny * scale),
            ) {
                return false;
            }
        }
    }
    !segments.is_full()
}

/// The payload of tile `z/x/y` with its segments; the empty payload when there are none.
pub fn encode(z: u8, x: u32, y: u32, weights: SegmentWeights) -> Vec<u8> {
    // Accumulation stops at the cap, so the keys (sorted) are the payload.
    let selected: Vec<SegmentKey> = weights.into_keys().collect();
    if selected.is_empty() {
        return empty_payload();
    }
    let blob_len = selected.len() * SEGMENT_BYTES;
    let mut out = Vec::with_capacity(TILE_HEADER_BYTES + TILE_DIRECTORY_BYTES + blob_len);
    push_u32(&mut out, FORMAT_VERSION);
    push_u32(&mut out, 1);
    push_u32(&mut out, u32::from(z));
    push_u32(&mut out, x);
    push_u32(&mut out, y);
    push_u32(
        &mut out,
        u32::try_from(blob_len).expect("a tile's segments fit u32"),
    );
    for s in selected {
        for v in [s.x1, s.y1, s.x2, s.y2] {
            out.extend_from_slice(&v.to_le_bytes());
        }
    }
    out
}

/// The payload of a tile with no segment: header only, tile count 0.
pub fn empty_payload() -> Vec<u8> {
    empty_payload_version(FORMAT_VERSION)
}

/// The empty payload of format `version`.
pub fn empty_payload_version(version: u32) -> Vec<u8> {
    let mut out = Vec::with_capacity(TILE_HEADER_BYTES);
    push_u32(&mut out, version);
    push_u32(&mut out, 0);
    out
}

/// The payload v2 of tile `z/x/y` with its segments, days, speed bins and weights; the empty v2
/// payload when there are none. Only the days a segment refers to are listed, newest first; past
/// [`MAX_SEGMENTS_PER_TILE`] distinct segments only the heaviest are kept.
pub fn encode_v2(z: u8, x: u32, y: u32, segments: &TileSegments) -> Vec<u8> {
    let (days, picked) = segments.payload_parts();
    if picked.is_empty() {
        return empty_payload_version(FORMAT_VERSION_V2);
    }
    let mut out = Vec::with_capacity(
        TILE_HEADER_BYTES + 20 + days.len() * DAY_BYTES + picked.len() * SEGMENT_V2_BYTES,
    );
    push_u32(&mut out, FORMAT_VERSION_V2);
    push_u32(&mut out, 1);
    push_u32(&mut out, u32::from(z));
    push_u32(&mut out, x);
    push_u32(&mut out, y);
    push_u32(&mut out, u32::try_from(days.len()).expect("below NO_DAY"));
    for day in &days {
        out.extend_from_slice(day.as_bytes());
    }
    push_u32(
        &mut out,
        u32::try_from(picked.len()).expect("at most MAX_SEGMENTS_PER_TILE"),
    );
    for (key, meta) in picked {
        for v in [key.x1, key.y1, key.x2, key.y2] {
            out.extend_from_slice(&v.to_le_bytes());
        }
        out.extend_from_slice(&meta.day.to_le_bytes());
        out.push(meta.speed);
        out.push(meta.weight);
    }
    out
}

/// A decoded payload v2: the day list and each segment with its day index, speed bin and weight.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DecodedV2 {
    pub days: Vec<String>,
    pub segments: Vec<(SegmentKey, SegmentMeta)>,
}

/// Decodes a payload v2; `None` when malformed (a day index past the list other than
/// [`NO_DAY`], a speed bin above [`MAX_SPEED_BIN`] other than [`NO_SPEED`], a zero weight or
/// trailing bytes included).
pub fn decode_v2(payload: &[u8]) -> Option<DecodedV2> {
    let u32_at = |i: usize| -> Option<u32> {
        Some(u32::from_le_bytes(payload.get(i..i + 4)?.try_into().ok()?))
    };
    if u32_at(0)? != FORMAT_VERSION_V2 {
        return None;
    }
    match u32_at(4)? {
        0 => (payload.len() == TILE_HEADER_BYTES).then(|| DecodedV2 {
            days: Vec::new(),
            segments: Vec::new(),
        }),
        1 => {
            let day_count = usize::try_from(u32_at(20)?).ok()?;
            let mut at = 24usize;
            let mut days = Vec::with_capacity(day_count.min(usize::from(NO_DAY)));
            for _ in 0..day_count {
                let bytes = payload.get(at..at + DAY_BYTES)?;
                days.push(std::str::from_utf8(bytes).ok()?.to_owned());
                at += DAY_BYTES;
            }
            let count = usize::try_from(u32_at(at)?).ok()?;
            at += 4;
            let blob = payload.get(at..)?;
            if blob.len() != count.checked_mul(SEGMENT_V2_BYTES)? {
                return None;
            }
            let i16_at = |c: &[u8], i: usize| i16::from_le_bytes([c[i], c[i + 1]]);
            let mut segments = Vec::with_capacity(count);
            for c in blob.as_chunks::<SEGMENT_V2_BYTES>().0 {
                let day = u16::from_le_bytes([c[8], c[9]]);
                let (speed, weight) = (c[10], c[11]);
                if (day != NO_DAY && usize::from(day) >= days.len())
                    || (speed != NO_SPEED && speed > MAX_SPEED_BIN)
                    || weight == 0
                {
                    return None;
                }
                segments.push((
                    SegmentKey {
                        x1: i16_at(c, 0),
                        y1: i16_at(c, 2),
                        x2: i16_at(c, 4),
                        y2: i16_at(c, 6),
                    },
                    SegmentMeta { day, speed, weight },
                ));
            }
            Some(DecodedV2 { days, segments })
        }
        _ => None,
    }
}

/// The payload v1 of the same tile as payload v2 `payload` (the segments alone, in the same
/// order); `None` when `payload` is malformed. The hub stores v2 and serves v1 from it.
pub fn v1_from_v2(payload: &[u8]) -> Option<Vec<u8>> {
    let decoded = decode_v2(payload)?;
    if decoded.segments.is_empty() {
        return Some(empty_payload());
    }
    let u32_at = |i: usize| u32::from_le_bytes(payload[i..i + 4].try_into().expect("checked"));
    let (z, x, y) = (u32_at(8), u32_at(12), u32_at(16));
    let blob_len = decoded.segments.len() * SEGMENT_BYTES;
    let mut out = Vec::with_capacity(TILE_HEADER_BYTES + TILE_DIRECTORY_BYTES + blob_len);
    push_u32(&mut out, FORMAT_VERSION);
    push_u32(&mut out, 1);
    push_u32(&mut out, z);
    push_u32(&mut out, x);
    push_u32(&mut out, y);
    push_u32(&mut out, u32::try_from(blob_len).ok()?);
    for (s, _) in decoded.segments {
        for v in [s.x1, s.y1, s.x2, s.y2] {
            out.extend_from_slice(&v.to_le_bytes());
        }
    }
    Some(out)
}

/// Decodes a payload into its segments (for tests and tools); `None` when malformed.
pub fn decode(payload: &[u8]) -> Option<Vec<SegmentKey>> {
    let u32_at = |i: usize| -> Option<u32> {
        Some(u32::from_le_bytes(payload.get(i..i + 4)?.try_into().ok()?))
    };
    if u32_at(0)? != FORMAT_VERSION {
        return None;
    }
    match u32_at(4)? {
        0 => (payload.len() == TILE_HEADER_BYTES).then(Vec::new),
        1 => {
            let len = usize::try_from(u32_at(20)?).ok()?;
            let blob = payload.get(24..)?;
            if blob.len() != len || !len.is_multiple_of(SEGMENT_BYTES) {
                return None;
            }
            let i16_at = |c: &[u8], i: usize| i16::from_le_bytes([c[i], c[i + 1]]);
            Some(
                blob.as_chunks::<SEGMENT_BYTES>()
                    .0
                    .iter()
                    .map(|c| SegmentKey {
                        x1: i16_at(c, 0),
                        y1: i16_at(c, 2),
                        x2: i16_at(c, 4),
                        y2: i16_at(c, 6),
                    })
                    .collect(),
            )
        }
        _ => None,
    }
}

/// The pixel of normalised `(nx, ny)` in tile `x/y` at zoom `z`, as the tile build rounds it.
pub fn tile_pixel(nx: f64, ny: f64, z: u8, x: u32, y: u32) -> (i32, i32) {
    let scale = f64::from(1_u32 << z) * f64::from(TILE_SIZE);
    world_to_tile_pixel(nx * scale, ny * scale, x, y)
}

fn push_u32(output: &mut Vec<u8>, value: u32) {
    output.extend_from_slice(&value.to_le_bytes());
}

/// Adds the segment to the target tile when the donor's tile walk visits that tile, clipped to
/// [`CLIP_MARGIN`] around it. A cheap rectangle test first skips segments nowhere near it. Every
/// draw, a repeat included, counts towards the work budget; returns false when it is reached.
fn add_world_segment(
    output: &mut TileSegments,
    (z, tx, ty): (u8, u32, u32),
    (start_x, start_y): (f64, f64),
    (end_x, end_y): (f64, f64),
) -> bool {
    if output.is_full() {
        return false;
    }
    let size = f64::from(TILE_SIZE);
    let (left, top) = (f64::from(tx) * size, f64::from(ty) * size);
    if start_x.max(end_x) < left - 1.0
        || start_x.min(end_x) > left + size + 1.0
        || start_y.max(end_y) < top - 1.0
        || start_y.min(end_y) > top + size + 1.0
    {
        return true;
    }
    // Not full, so at least one unit is left; the walk takes no more than what is left.
    let mut remaining = output.work_limit - output.work;
    let mut hit = false;
    output.work += visit_crossed_tiles(start_x, start_y, end_x, end_y, z, |x, y| {
        hit = x == tx && y == ty;
        remaining -= 1;
        !hit && remaining > 0
    });
    if !hit {
        return !output.is_full();
    }
    let (sx, sy) = (start_x - left, start_y - top);
    let (ex, ey) = (end_x - left, end_y - top);
    let Some(((sx, sy), (ex, ey))) = clip((sx, sy), (ex, ey), -CLIP_MARGIN, size + CLIP_MARGIN)
    else {
        return true;
    };
    let start = (sx.round() as i32, sy.round() as i32);
    let end = (ex.round() as i32, ey.round() as i32);
    if start == end {
        return true;
    }
    let (Ok(x1), Ok(y1), Ok(x2), Ok(y2)) = (
        i16::try_from(start.0),
        i16::try_from(start.1),
        i16::try_from(end.0),
        i16::try_from(end.1),
    ) else {
        return true;
    };
    output.draw(SegmentKey { x1, y1, x2, y2 });
    !output.is_full()
}

/// Liang-Barsky: the part of segment `a`-`b` inside the square `lo..=hi` on both axes.
fn clip(a: (f64, f64), b: (f64, f64), lo: f64, hi: f64) -> Option<((f64, f64), (f64, f64))> {
    let (dx, dy) = (b.0 - a.0, b.1 - a.1);
    let (mut t0, mut t1) = (0.0f64, 1.0f64);
    for (p, q) in [
        (-dx, a.0 - lo),
        (dx, hi - a.0),
        (-dy, a.1 - lo),
        (dy, hi - a.1),
    ] {
        if p == 0.0 {
            if q < 0.0 {
                return None;
            }
        } else {
            let r = q / p;
            if p < 0.0 {
                t0 = t0.max(r);
            } else {
                t1 = t1.min(r);
            }
        }
    }
    if t0 > t1 {
        return None;
    }
    let at = |t: f64| (a.0 + t * dx, a.1 + t * dy);
    Some((
        if t0 > 0.0 { at(t0) } else { a },
        if t1 < 1.0 { at(t1) } else { b },
    ))
}

#[inline]
fn mercator_y(latitude: f64) -> f64 {
    let radians = latitude
        .clamp(-WEB_MERCATOR_MAX_LATITUDE, WEB_MERCATOR_MAX_LATITUDE)
        .to_radians();
    ((1.0 - (radians.tan() + 1.0 / radians.cos()).ln() / std::f64::consts::PI) / 2.0)
        .clamp(0.0, 1.0)
}

#[inline]
fn world_to_tile_pixel(world_x: f64, world_y: f64, tile_x: u32, tile_y: u32) -> (i32, i32) {
    let size = f64::from(TILE_SIZE);
    (
        (world_x - f64::from(tile_x) * size).round() as i32,
        (world_y - f64::from(tile_y) * size).round() as i32,
    )
}

/// Walks the tiles the segment crosses in order, calling `visit` on each until it returns false;
/// returns the tiles visited.
fn visit_crossed_tiles(
    start_world_x: f64,
    start_world_y: f64,
    end_world_x: f64,
    end_world_y: f64,
    zoom: u8,
    mut visit: impl FnMut(u32, u32) -> bool,
) -> usize {
    let size = f64::from(TILE_SIZE);
    let max_tile = ((1_u32 << zoom) - 1) as i32;
    let max_world = f64::from(1_u32 << zoom) * size - 0.0001;
    let mut start_x = start_world_x.clamp(0.0, max_world);
    let mut start_y = start_world_y.clamp(0.0, max_world);
    let mut end_x = end_world_x.clamp(0.0, max_world);
    let mut end_y = end_world_y.clamp(0.0, max_world);
    if (start_x % size).abs() < f64::EPSILON && end_x < start_x {
        start_x -= 0.0001;
    }
    if (start_y % size).abs() < f64::EPSILON && end_y < start_y {
        start_y -= 0.0001;
    }
    if (end_x % size).abs() < f64::EPSILON && end_x > start_x {
        end_x -= 0.0001;
    }
    if (end_y % size).abs() < f64::EPSILON && end_y > start_y {
        end_y -= 0.0001;
    }
    let mut tile_x = (start_x / size).floor() as i32;
    let mut tile_y = (start_y / size).floor() as i32;
    let end_tile_x = (end_x / size).floor() as i32;
    let end_tile_y = (end_y / size).floor() as i32;
    let dx = end_x - start_x;
    let dy = end_y - start_y;
    let sign = |d: f64| d.partial_cmp(&0.0).map_or(0, |o| o as i32);
    let (step_x, step_y) = (sign(dx), sign(dy));
    let inv_dx = if dx.abs() > f64::EPSILON {
        1.0 / dx.abs()
    } else {
        f64::INFINITY
    };
    let inv_dy = if dy.abs() > f64::EPSILON {
        1.0 / dy.abs()
    } else {
        f64::INFINITY
    };
    let mut max_x = if step_x > 0 {
        ((f64::from(tile_x + 1) * size) - start_x) * inv_dx
    } else if step_x < 0 {
        (start_x - f64::from(tile_x) * size) * inv_dx
    } else {
        f64::INFINITY
    };
    let mut max_y = if step_y > 0 {
        ((f64::from(tile_y + 1) * size) - start_y) * inv_dy
    } else if step_y < 0 {
        (start_y - f64::from(tile_y) * size) * inv_dy
    } else {
        f64::INFINITY
    };
    let delta_x = if step_x == 0 {
        f64::INFINITY
    } else {
        size * inv_dx
    };
    let delta_y = if step_y == 0 {
        f64::INFINITY
    } else {
        size * inv_dy
    };
    let mut iterations = 0;
    let mut visited = 0;
    while tile_x >= 0
        && tile_x <= max_tile
        && tile_y >= 0
        && tile_y <= max_tile
        && iterations < 4096
    {
        visited += 1;
        if !visit(tile_x as u32, tile_y as u32) || tile_x == end_tile_x && tile_y == end_tile_y {
            break;
        }
        if max_x < max_y {
            tile_x += step_x;
            max_x += delta_x;
        } else if max_y < max_x {
            tile_y += step_y;
            max_y += delta_y;
        } else {
            tile_x += step_x;
            tile_y += step_y;
            max_x += delta_x;
            max_y += delta_y;
        }
        iterations += 1;
    }
    visited
}

/// Whether the segment is drawn: shorter than the render limit, not across the antimeridian and
/// not wholly beyond the map's edge latitude (it would only collapse onto the edge row). The
/// longitude difference is taken unwrapped, as the phone's zone filter projects a raw edge, so a
/// hop across the antimeridian is the long way round and never drawn. The point boxes of
/// `store::tiles` rely on both rules.
#[inline]
fn renderable_segment(start: ProjectedPoint, end: ProjectedPoint) -> bool {
    const LAT_M: f64 = 111_320.0;
    if (end.nx - start.nx).abs() > 0.5 {
        return false;
    }
    if start.lat.min(end.lat) > WEB_MERCATOR_MAX_LATITUDE
        || start.lat.max(end.lat) < -WEB_MERCATOR_MAX_LATITUDE
    {
        return false;
    }
    let cosine = start.lat.to_radians().cos();
    let dy = (end.lat - start.lat) * LAT_M;
    let dx = (end.lon - start.lon) * LAT_M * cosine;
    dy * dy + dx * dx < MAX_RENDER_SEGMENT_METERS * MAX_RENDER_SEGMENT_METERS
}

#[inline]
fn valid_coordinate(lat: f64, lon: f64) -> bool {
    lat.is_finite()
        && lon.is_finite()
        && (-90.0..=90.0).contains(&lat)
        && (-180.0..=180.0).contains(&lon)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn line(coordinates: Vec<[f64; 2]>) -> Line {
        Line {
            source: "phone".into(),
            mean_speed_mps: None,
            coordinates,
        }
    }

    /// The tile holding `(lat, lon)` at `z`.
    fn tile_of(lat: f64, lon: f64, z: u8) -> (u32, u32) {
        let (nx, ny) = normalised(lat, lon).unwrap();
        let n = f64::from(1u32 << z);
        ((nx * n) as u32, (ny * n) as u32)
    }

    #[test]
    fn tiles_build_known_segments_and_round_trip() {
        // Three vertices about 100 m apart going east.
        let l = line(vec![[10.0, 50.0], [10.0014, 50.0], [10.0028, 50.0]]);
        let z = 14;
        let (x, y) = tile_of(50.0, 10.0014, z);
        let mut w = TileSegments::new();
        add_lines(&mut w, std::slice::from_ref(&l), z, x, y);
        add_lines(&mut w, std::slice::from_ref(&l), z, x, y);
        assert!(!w.weights().is_empty());
        assert!(
            w.weights().values().all(|&n| n == 2),
            "a repeated line weighs twice"
        );
        let payload = encode(z, x, y, w.weights().clone());
        assert_eq!(&payload[..8], &[1, 0, 0, 0, 1, 0, 0, 0]);
        let segments = decode(&payload).unwrap();
        assert_eq!(segments, w.weights().keys().copied().collect::<Vec<_>>());
        // A tile far away holds nothing, and the empty payload is the header alone.
        let mut far = TileSegments::new();
        add_lines(&mut far, &[l], z, x + 5, y);
        assert!(far.weights().is_empty());
        assert_eq!(encode(z, x + 5, y, far.into_weights()), empty_payload());
        assert_eq!(decode(&empty_payload()), Some(Vec::new()));
        assert_eq!(decode(&[2, 0, 0, 0, 0, 0, 0, 0]), None);
    }

    #[test]
    fn tiles_endpoints_are_rounded_geometry_vertices() {
        let coords: Vec<[f64; 2]> = (0..40)
            .map(|i| {
                let t = f64::from(i);
                [19.0 + t * 0.0009, 47.5 + (t * 0.7).sin() * 0.0005]
            })
            .collect();
        let l = line(coords.clone());
        for z in [10u8, 13, 16] {
            let (x, y) = tile_of(47.5, 19.018, z);
            let mut w = TileSegments::new();
            add_lines(&mut w, std::slice::from_ref(&l), z, x, y);
            assert!(!w.weights().is_empty(), "z{z}");
            let vertices: Vec<(i32, i32)> = coords
                .iter()
                .map(|&[lon, lat]| {
                    let (nx, ny) = normalised(lat, lon).unwrap();
                    tile_pixel(nx, ny, z, x, y)
                })
                .collect();
            for s in w.weights().keys() {
                for p in [(s.x1, s.y1), (s.x2, s.y2)] {
                    let p = (i32::from(p.0), i32::from(p.1));
                    assert!(vertices.contains(&p), "z{z}: {p:?} is not a vertex");
                }
            }
        }
    }

    #[test]
    fn tiles_skip_long_jumps_and_do_not_wrap_the_antimeridian() {
        // A 10 km jump is a gap, not a route.
        let jump = line(vec![[10.0, 50.0], [10.14, 50.0]]);
        let z = 8;
        let (x, y) = tile_of(50.0, 10.0, z);
        let mut w = TileSegments::new();
        add_lines(&mut w, &[jump], z, x, y);
        assert!(w.weights().is_empty());
        // Review input: a 50 m zone at (0, 179.999). The phone's zone filter projects the raw edge
        // (0, 179.998) to (0, -179.998) unwrapped, the long way round, and leaves it intact; the
        // tile must not draw the short hop east through the zone centre, on either side.
        let hop = line(vec![[179.998, 0.0], [-179.998, 0.0]]);
        let z = 16;
        for tx in [65_535u32, 0] {
            let mut w = TileSegments::new();
            add_lines(&mut w, std::slice::from_ref(&hop), z, tx, 32_768);
            add_lines(&mut w, std::slice::from_ref(&hop), z, tx, 32_767);
            assert!(w.weights().is_empty(), "tile {tx}: {w:?}");
        }
    }

    #[test]
    fn tiles_clip_long_segments_instead_of_dropping_them() {
        // Review input: 4.65 km from (84, 10) to (84, 10.4) crosses 16/34588/2011, but its far end
        // is about 37 500 pixels away, beyond i16.
        let l = line(vec![[10.0, 84.0], [10.4, 84.0]]);
        let mut w = TileSegments::new();
        add_lines(&mut w, std::slice::from_ref(&l), 16, 34_588, 2_011);
        assert_eq!(w.weights().len(), 1, "{w:?}");
        let s = *w.weights().keys().next().unwrap();
        for v in [s.x1, s.y1, s.x2, s.y2] {
            assert!(
                f64::from(v).abs() <= f64::from(TILE_SIZE) + CLIP_MARGIN,
                "{s:?}"
            );
        }
        // From the vertex at x 228 to the clip margin east of the tile.
        assert_eq!((s.x1.min(s.x2), s.x1.max(s.x2)), (228, 1536), "{s:?}");
    }

    #[test]
    fn tiles_draw_a_two_point_line_from_the_origin() {
        // Review input: (0, 0) is a valid coordinate.
        let l = line(vec![[0.0, 0.0], [0.002, 0.0]]);
        let mut w = TileSegments::new();
        add_lines(&mut w, std::slice::from_ref(&l), 13, 4_096, 4_096);
        assert_eq!(w.weights().len(), 1);
    }

    /// One draw of a unit segment number `i` inside tile 16/100/100, on the current day.
    fn draw_unit(w: &mut TileSegments, i: usize) -> bool {
        let (left, top) = (100.0 * 512.0, 100.0 * 512.0);
        let (a, b) = ((i % 500) as f64, ((i / 500) % 500) as f64);
        let dy = (i / 250_000) as f64;
        add_world_segment(
            w,
            (16, 100, 100),
            (left + a, top + b),
            (left + a + 1.0, top + b + dy),
        )
    }

    #[test]
    fn tiles_stop_at_the_work_budget_not_at_the_payload_cap() {
        // Review input (9B): the build used to stop at 200 000 draws, newest day first, so on a
        // dense tile the oldest days were never read. Now the payload cap thins and only the work
        // budget stops the build.
        let mut w = TileSegments::new();
        for i in 0..MAX_SEGMENTS_PER_TILE + 10 {
            assert!(draw_unit(&mut w, i), "below the work budget");
        }
        assert_eq!(w.len(), MAX_SEGMENTS_PER_TILE + 10, "held while building");
        let mut i = 0;
        while draw_unit(&mut w, i % 1000) {
            i += 1;
        }
        assert_eq!(w.drawn(), MAX_DRAWS_PER_TILE);
        assert!(!draw_unit(&mut w, 0), "refused once the budget is spent");
        assert!(!add_lines(
            &mut w,
            &[line(vec![[0.0, 0.0], [0.002, 0.0]])],
            13,
            4_096,
            4_096
        ));
    }

    /// Issue #129: vertices in one pixel, or edges that never reach the tile, drew nothing, so
    /// the draw budget never stopped a build however much history it projected. Every projected
    /// vertex and visited tile now counts, and an edge's walk stops at the tile it is drawn in.
    #[test]
    fn tiles_stop_at_the_work_budget_when_little_is_drawn() {
        // 200,000 vertices within a metre of (50, 10): one pixel at z2.
        let dense = line(
            (0..200_000)
                .map(|i| [10.0 + (i % 7) as f64 * 1e-6, 50.0])
                .collect(),
        );
        let (x, y) = tile_of(50.0, 10.0, 2);
        let mut unbounded = TileSegments::with_limits(MAX_DRAWS_PER_TILE, usize::MAX);
        assert!(add_lines(
            &mut unbounded,
            std::slice::from_ref(&dense),
            2,
            x,
            y
        ));
        assert_eq!((unbounded.drawn(), unbounded.work()), (0, 200_000));
        let mut bounded = TileSegments::with_limits(MAX_DRAWS_PER_TILE, 10_000);
        assert!(!add_lines(&mut bounded, &[dense], 2, x, y));
        assert_eq!((bounded.drawn(), bounded.work()), (0, 10_000));

        // An edge from inside tile 16/100/100 eastwards across 3 more: drawn after one visit.
        let mut w = TileSegments::new();
        let (left, top) = (100.0 * 512.0, 100.0 * 512.0);
        assert!(add_world_segment(
            &mut w,
            (16, 100, 100),
            (left + 10.0, top + 10.0),
            (left + 4.0 * 512.0 - 10.0, top + 20.0),
        ));
        assert_eq!((w.drawn(), w.work()), (1, 1));
        // From the far end, the walk reaches it last: four visits.
        let mut w = TileSegments::new();
        assert!(add_world_segment(
            &mut w,
            (16, 100, 100),
            (left + 4.0 * 512.0 - 10.0, top + 20.0),
            (left + 10.0, top + 10.0),
        ));
        assert_eq!((w.drawn(), w.work()), (1, 4));
    }

    /// Round 2 review: the work budget must never cut a realistic all-history tile. 385 days of
    /// ordinary walks (2,000 to 5,000 level-3 vertices a day, within 15 km of home) build at z2
    /// to z7 exactly as without any budget, and at z7 every day draws.
    #[test]
    fn tiles_a_realistic_all_history_tile_is_never_cut_by_the_work_budget() {
        let mut seed = 0x5eed_u64;
        let mut next = move || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            (seed >> 11) as f64 / (1u64 << 53) as f64
        };
        let (home_lat, home_lon): (f64, f64) = (47.4979, 19.0402);
        let m_lat = 1.0 / 111_320.0;
        let m_lon = m_lat / home_lat.to_radians().cos();
        let days: Vec<(String, Vec<Line>)> = (0..385i64)
            .map(|d| {
                let n = 2_000 + (next() * 3_000.0) as usize;
                let (mut x, mut y) = ((next() - 0.5) * 30_000.0, (next() - 0.5) * 30_000.0);
                let mut heading = next() * std::f64::consts::TAU;
                let points: Vec<[f64; 2]> = (0..n)
                    .map(|_| {
                        heading += (next() - 0.5) * 0.6;
                        x += 12.0 * heading.cos();
                        y += 12.0 * heading.sin();
                        [home_lon + x * m_lon, home_lat + y * m_lat]
                    })
                    .collect();
                // From 2025-01-01, one day each.
                let day = super::super::format_utc_ms(1_735_689_600_000 + d * 86_400_000)[..10]
                    .to_owned();
                (
                    day,
                    points.chunks(n / 4 + 1).map(|c| line(c.to_vec())).collect(),
                )
            })
            .collect();
        let mut most_work = 0;
        for z in 2..=7u8 {
            let (x, y) = tile_of(home_lat, home_lon, z);
            let build = |mut segments: TileSegments| {
                for offset in spread_order(days.len()) {
                    let (day, lines) = &days[days.len() - 1 - offset];
                    segments.begin_day(day);
                    add_lines(&mut segments, lines, z, x, y);
                }
                segments
            };
            let bounded = build(TileSegments::new());
            let unbounded = build(TileSegments::with_limits(usize::MAX, usize::MAX));
            assert!(!bounded.is_full(), "z{z}: the budget was reached");
            assert_eq!(bounded.work(), unbounded.work());
            assert_eq!(
                encode_v2(z, x, y, &bounded),
                encode_v2(z, x, y, &unbounded),
                "z{z}"
            );
            if z == 7 {
                // 385 before a segment walked both ways was merged (M5): four days now draw only
                // segments a newer day also drew, the other way, and are not listed.
                assert_eq!(bounded.days().len(), 381);
            }
            most_work = most_work.max(bounded.work());
        }
        println!("realistic all-history tile: most work {most_work} of {MAX_WORK_PER_TILE}");
    }

    #[test]
    fn tiles_hold_a_bounded_number_of_distinct_segments_while_building() {
        let mut w = TileSegments::new();
        for i in 0..MAX_DISTINCT_WHILE_BUILDING + 100 {
            draw_unit(&mut w, i);
        }
        assert_eq!(w.len(), MAX_DISTINCT_WHILE_BUILDING);
        // A held segment still gains weight.
        draw_unit(&mut w, 0);
        assert_eq!(w.weights()[&w.weights().keys().next().copied().unwrap()], 2);
    }

    #[test]
    fn tiles_cap_a_payload_at_16384_segments() {
        // Review input (B3b): a saturated 65 536-segment city tile drew in about 300 ms on the Mac;
        // the cap is a quarter of that so a dense tile draws in about 100 ms. Mirrored by the phone's
        // `RouteTilePayload.segmentBudget`.
        assert_eq!(MAX_SEGMENTS_PER_TILE, 16_384);
        assert_eq!(MAX_DISTINCT_WHILE_BUILDING, 262_144);
        let mut w = TileSegments::new();
        w.begin_day("2026-06-14");
        for i in 0..2 * MAX_SEGMENTS_PER_TILE {
            draw_unit(&mut w, i);
        }
        let payload = encode_v2(16, 100, 100, &w);
        assert_eq!(decode_v2(&payload).unwrap().segments.len(), 16_384);
        assert!(payload.len() <= 16_384 * SEGMENT_V2_BYTES + 64);
    }

    #[test]
    fn tiles_thin_by_weight_never_by_age() {
        // More distinct segments than the payload holds: the heaviest stay, whatever their day.
        let mut w = TileSegments::new();
        w.begin_day("2026-06-14");
        for i in 0..MAX_SEGMENTS_PER_TILE {
            draw_unit(&mut w, i);
        }
        // The oldest day draws 100 segments of its own three times each.
        w.begin_day("2016-01-01");
        for _ in 0..3 {
            for i in MAX_SEGMENTS_PER_TILE..MAX_SEGMENTS_PER_TILE + 100 {
                draw_unit(&mut w, i);
            }
        }
        let payload = encode_v2(16, 100, 100, &w);
        let decoded = decode_v2(&payload).unwrap();
        assert_eq!(decoded.segments.len(), MAX_SEGMENTS_PER_TILE);
        assert_eq!(decoded.days, ["2026-06-14", "2016-01-01"]);
        let old: Vec<_> = decoded
            .segments
            .iter()
            .filter(|(_, m)| m.day == 1)
            .collect();
        assert_eq!(old.len(), 100, "the old, heavier segments are all kept");
        assert!(old.iter().all(|(_, m)| m.weight == 3));
        let keys: Vec<SegmentKey> = decoded.segments.iter().map(|(k, _)| *k).collect();
        assert!(keys.windows(2).all(|p| p[0] < p[1]), "sorted, distinct");
    }

    #[test]
    fn tiles_thinning_keeps_every_day_with_its_best_segment() {
        // Review input (B3 medium 9): a day with one weight-1 segment whose hash sorts after the
        // 16 384 segments of another day used to vanish from the tile and its day list.
        let mut w = TileSegments::new();
        w.begin_day("2026-06-14");
        // 16,385 candidates: the first 16,384 units and unit 64,029, known to hash above them all.
        // The highest is the lone segment of the older day; the others fill the newer one.
        let hash = |i: usize| {
            let (a, b) = ((i % 500) as i16, ((i / 500) % 500) as i16);
            key_hash(SegmentKey {
                x1: a,
                y1: b,
                x2: a + 1,
                y2: b,
            })
        };
        let candidates = (0..MAX_SEGMENTS_PER_TILE).chain([64_029]);
        let lone = candidates.clone().max_by_key(|&i| hash(i)).unwrap();
        assert_eq!(lone, 64_029, "above every segment of the newer day");
        for i in candidates.filter(|&i| i != lone) {
            draw_unit(&mut w, i);
        }
        assert_eq!(w.len(), MAX_SEGMENTS_PER_TILE);
        w.begin_day("2016-01-01");
        draw_unit(&mut w, lone);
        let decoded = decode_v2(&encode_v2(16, 100, 100, &w)).unwrap();
        assert_eq!(decoded.segments.len(), MAX_SEGMENTS_PER_TILE);
        assert_eq!(decoded.days, ["2026-06-14", "2016-01-01"]);
        assert_eq!(
            decoded.segments.iter().filter(|(_, m)| m.day == 1).count(),
            1
        );
    }

    #[test]
    fn tiles_thinning_keeps_the_newest_days_when_days_outnumber_the_cap() {
        let mut w = TileSegments::new();
        // Consecutive civil dates from 2000-01-01, one unit segment each.
        let day = |i: usize| {
            let ms = 946_684_800_000 + i64::try_from(i).unwrap() * 86_400_000;
            super::super::format_utc_ms(ms)[..10].to_owned()
        };
        let count = MAX_SEGMENTS_PER_TILE + 50;
        for i in 0..count {
            w.begin_day(&day(i));
            draw_unit(&mut w, i);
        }
        let decoded = decode_v2(&encode_v2(16, 100, 100, &w)).unwrap();
        assert_eq!(decoded.segments.len(), MAX_SEGMENTS_PER_TILE);
        assert!(
            decoded
                .days
                .iter()
                .all(|d| super::super::parse_date(d).is_some()),
            "civil dates"
        );
        // Exactly the newest days, newest first: the 50 oldest are gone.
        let newest: Vec<String> = (50..count).rev().map(day).collect();
        assert_eq!(decoded.days, newest);
        let mut kept = Vec::with_capacity(decoded.segments.len());
        for (key, meta) in &decoded.segments {
            let i = usize::try_from(key.y1).unwrap() * 500 + usize::try_from(key.x1).unwrap();
            assert_eq!(usize::from(meta.day), count - 1 - i, "segment {i}");
            kept.push(i);
        }
        kept.sort_unstable();
        assert_eq!(kept, (50..count).collect::<Vec<_>>());
    }

    #[test]
    fn tiles_thin_equal_weights_evenly_over_age() {
        // Review input (20M bench): a z16 tile of GPS noise is nearly all weight 1; a newest-day
        // tie-break kept only the newest years. Two days, each drawing as many distinct segments
        // as the payload holds: both keep about half.
        let mut w = TileSegments::new();
        w.begin_day("2016-01-04");
        for i in 0..MAX_SEGMENTS_PER_TILE {
            draw_unit(&mut w, i);
        }
        w.begin_day("2025-12-31");
        for i in MAX_SEGMENTS_PER_TILE..2 * MAX_SEGMENTS_PER_TILE {
            draw_unit(&mut w, i);
        }
        let decoded = decode_v2(&encode_v2(16, 100, 100, &w)).unwrap();
        assert_eq!(decoded.segments.len(), MAX_SEGMENTS_PER_TILE);
        let newest = decoded.segments.iter().filter(|(_, m)| m.day == 0).count();
        let share = newest as f64 / MAX_SEGMENTS_PER_TILE as f64;
        assert!((0.45..0.55).contains(&share), "newest day share {share}");
    }

    #[test]
    fn tiles_weight_counts_draws_and_saturates() {
        let route = line(vec![[0.0, 0.0], [0.002, 0.0]]);
        let mut w = TileSegments::new();
        w.begin_day("2026-01-01");
        for _ in 0..300 {
            add_lines(&mut w, std::slice::from_ref(&route), 13, 4_096, 4_096);
        }
        let decoded = decode_v2(&encode_v2(13, 4_096, 4_096, &w)).unwrap();
        assert_eq!(decoded.segments.len(), 1);
        assert_eq!(decoded.segments[0].1.weight, 255);
        let mut once = TileSegments::new();
        add_lines(&mut once, &[route], 13, 4_096, 4_096);
        let decoded = decode_v2(&encode_v2(13, 4_096, 4_096, &once)).unwrap();
        assert_eq!(decoded.segments[0].1.weight, 1);
    }

    #[test]
    fn tiles_draw_runs_of_sub_pixel_steps_once_they_move_a_pixel() {
        // Review input (9B): at overview zooms every step of a level 3 line was shorter than a
        // pixel, rounded to a point and was dropped, so the tile lost the route. A walk of 200
        // steps of 50 m east at z7 (0.14 degrees, about 25.5 pixels) now draws.
        let coords: Vec<[f64; 2]> = (0..200)
            .map(|i| [10.0 + f64::from(i) * 0.000_7, 50.0])
            .collect();
        let z = 7;
        let (x, y) = tile_of(50.0, 10.07, z);
        let mut w = TileSegments::new();
        add_lines(&mut w, &[line(coords)], z, x, y);
        let weights = w.weights();
        assert!(!weights.is_empty(), "the route is drawn");
        let pixels: i32 = weights.keys().map(|s| i32::from(s.x2 - s.x1).abs()).sum();
        assert!(
            (25..=26).contains(&pixels),
            "about 25.5 pixels long: {pixels}"
        );
        // A gap still breaks the line: the sub-pixel run is not joined across it.
        let gapped = line(vec![
            [10.0, 50.0],
            [10.000_1, 50.0],
            [10.2, 50.0],
            [10.200_1, 50.0],
        ]);
        let mut g = TileSegments::new();
        add_lines(&mut g, &[gapped], z, x, y);
        assert!(g.is_empty(), "{g:?}");
    }

    #[test]
    fn tiles_spread_order_reads_every_age_early() {
        assert_eq!(spread_order(0).count(), 0);
        assert_eq!(spread_order(1).collect::<Vec<_>>(), [0]);
        assert_eq!(spread_order(5).collect::<Vec<_>>(), [0, 4, 2, 1, 3]);
        for n in [2usize, 3, 7, 8, 1000, 3650] {
            let mut order: Vec<usize> = spread_order(n).collect();
            // The first four reads already reach every quarter of the history, the oldest included.
            if n >= 8 {
                let mut quarters: Vec<usize> = order[..4].iter().map(|&i| i * 4 / n).collect();
                quarters.sort_unstable();
                assert_eq!(quarters, [0, 1, 2, 3], "{n}");
            }
            order.sort_unstable();
            assert_eq!(order, (0..n).collect::<Vec<_>>(), "a permutation of {n}");
        }
    }

    #[test]
    fn tiles_a_segment_keeps_its_newest_day_whatever_the_order() {
        let walk = Line {
            source: "phone".into(),
            mean_speed_mps: Some(1.4),
            coordinates: vec![[10.0, 50.0], [10.0014, 50.0]],
        };
        let drive = Line {
            mean_speed_mps: Some(20.0),
            ..walk.clone()
        };
        let z = 14;
        let (x, y) = tile_of(50.0, 10.0007, z);
        let mut w = TileSegments::new();
        w.begin_day("2020-01-01");
        add_lines(&mut w, std::slice::from_ref(&walk), z, x, y);
        w.begin_day("2026-01-01");
        add_lines(&mut w, &[drive], z, x, y);
        w.begin_day("2023-01-01");
        add_lines(&mut w, &[walk], z, x, y);
        let decoded = decode_v2(&encode_v2(z, x, y, &w)).unwrap();
        assert_eq!(decoded.days, ["2026-01-01"]);
        assert!(
            decoded
                .segments
                .iter()
                .all(|(_, m)| m.day == 0 && m.speed == speed_bin(Some(20.0)) && m.weight == 3)
        );
    }

    /// The speed-to-bin contract, mirrored in Tests/TrackexCoreTests/Codec/RouteTilePayloadTests.swift
    /// (`speedBinContract`): change both together.
    const SPEED_BIN_CONTRACT: [(f64, u8); 14] = [
        (0.0, 0),
        (0.25, 0),
        (0.2611, 1),
        (0.5, 16),
        (1.0, 32),
        (1.4, 39),
        (1.9444, 47),
        (4.1667, 64),
        (9.7222, 84),
        (13.9, 92),
        (25.0, 106),
        (36.0, 114),
        (250.0, 159),
        (1.0e6, 239),
    ];

    #[test]
    fn tiles_speed_bin_is_a_fine_log_bin_and_reads_back_inside_it() {
        assert_eq!(speed_bin(None), NO_SPEED);
        assert_eq!(speed_bin(Some(-1.0)), NO_SPEED);
        assert_eq!(speed_bin(Some(f64::NAN)), NO_SPEED);
        assert_eq!(speed_bin(Some(f64::INFINITY)), MAX_SPEED_BIN);
        for (v, bin) in SPEED_BIN_CONTRACT {
            assert_eq!(speed_bin(Some(v)), bin, "{v} m/s");
        }
        assert_eq!(speed_of_bin(NO_SPEED), None);
        assert_eq!(speed_of_bin(MAX_SPEED_BIN + 1), None);
        for bin in 1..MAX_SPEED_BIN {
            let v = speed_of_bin(bin).unwrap();
            assert_eq!(
                speed_bin(Some(v)),
                bin,
                "bin {bin} reads back inside itself"
            );
        }
        // Each bin is under 4.5 percent wide.
        let ratio = speed_of_bin(101).unwrap() / speed_of_bin(100).unwrap();
        assert!(ratio > 1.04 && ratio < 1.045, "{ratio}");
    }

    #[test]
    fn tiles_merge_a_segment_walked_both_ways_into_one_with_its_weight() {
        let there = Line {
            source: "phone".into(),
            mean_speed_mps: Some(1.4),
            coordinates: vec![[10.0, 50.0], [10.0014, 50.0], [10.0028, 50.0005]],
        };
        let back = Line {
            coordinates: there.coordinates.iter().rev().copied().collect(),
            ..there.clone()
        };
        let z = 14;
        let (x, y) = tile_of(50.0, 10.0014, z);
        let mut w = TileSegments::new();
        w.begin_day("2026-06-14");
        add_lines(&mut w, &[there, back], z, x, y);
        let decoded = decode_v2(&encode_v2(z, x, y, &w)).unwrap();
        let weights: Vec<u8> = decoded.segments.iter().map(|(_, m)| m.weight).collect();
        assert_eq!(weights, [2, 2], "{:?}", decoded.segments);
        // v1 lists each once too, still decodable as before.
        assert_eq!(decode(&encode(z, x, y, w.weights())).unwrap().len(), 2);
    }

    #[test]
    fn tiles_v2_carries_the_newest_days_bins_and_weights_and_v1_is_its_segments() {
        let walk = Line {
            source: "phone".into(),
            mean_speed_mps: Some(1.4),
            coordinates: vec![[10.0, 50.0], [10.0014, 50.0], [10.0028, 50.0]],
        };
        let drive = Line {
            mean_speed_mps: Some(20.0),
            coordinates: vec![[10.0, 50.001], [10.0028, 50.001]],
            ..walk.clone()
        };
        let unknown = Line {
            mean_speed_mps: None,
            coordinates: vec![[10.0, 50.002], [10.0028, 50.002]],
            ..walk.clone()
        };
        let z = 14;
        let (x, y) = tile_of(50.0, 10.0014, z);
        let mut w = TileSegments::new();
        w.begin_day("2026-06-14");
        add_lines(&mut w, &[walk.clone(), unknown], z, x, y);
        // A day whose every segment is also drawn by a newer day is not listed.
        w.begin_day("2026-06-13");
        add_lines(&mut w, std::slice::from_ref(&walk), z, x, y);
        w.begin_day("2026-06-12");
        add_lines(&mut w, &[drive, walk], z, x, y);
        assert_eq!(w.days(), ["2026-06-14", "2026-06-12"]);
        let payload = encode_v2(z, x, y, &w);
        assert_eq!(&payload[..8], &[2, 0, 0, 0, 1, 0, 0, 0]);
        let decoded = decode_v2(&payload).unwrap();
        assert_eq!(decoded.days, w.days());
        // Every segment, the walk's two included: no two can hide one another.
        let mut metas: Vec<(u8, u16, u8)> = decoded
            .segments
            .iter()
            .map(|(_, m)| (m.speed, m.day, m.weight))
            .collect();
        metas.sort_unstable();
        assert_eq!(
            metas,
            [
                (speed_bin(Some(1.4)), 0, 3),
                (speed_bin(Some(1.4)), 0, 3),
                (speed_bin(Some(20.0)), 1, 1),
                (NO_SPEED, 0, 1)
            ],
            "walk (three draws) and unknown on the first day, the drive on the third"
        );
        let keys: Vec<SegmentKey> = decoded.segments.iter().map(|(k, _)| *k).collect();
        assert_eq!(keys, w.weights().keys().copied().collect::<Vec<_>>());
        let v1 = v1_from_v2(&payload).unwrap();
        assert_eq!(v1, encode(z, x, y, w.into_weights()));
        // Empty, malformed and out-of-range payloads.
        let empty = TileSegments::new();
        assert_eq!(encode_v2(z, x, y, &empty), empty_payload_version(2));
        assert_eq!(v1_from_v2(&empty_payload_version(2)), Some(empty_payload()));
        assert!(decode_v2(&payload[..payload.len() - 1]).is_none());
        assert!(decode_v2(&empty_payload()).is_none());
        let first = payload.len() - keys.len() * 12;
        let mut bad_day = payload.clone();
        bad_day[first + 8..first + 10].copy_from_slice(&7u16.to_le_bytes());
        assert!(decode_v2(&bad_day).is_none());
        let mut bad_speed = payload.clone();
        bad_speed[first + 10] = MAX_SPEED_BIN + 1;
        assert!(decode_v2(&bad_speed).is_none());
        let mut no_weight = payload.clone();
        no_weight[first + 11] = 0;
        assert!(decode_v2(&no_weight).is_none());
    }

    #[test]
    fn tiles_line_boxes_skip_only_lines_that_cannot_reach_the_tile() {
        // Pseudo-random short lines around one z13 tile, the poles and the antimeridian: the lines
        // a box lets through draw exactly the segments of all the lines.
        let mut seed: u64 = 0x5eed;
        let mut next = || {
            seed = seed.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1);
            (seed >> 11) as f64 / (1_u64 << 53) as f64
        };
        let tiles = [
            (13, 4096, 4096),
            (13, 4323, 1),
            (13, 0, 8191),
            (6, 63, 0),
            (2, 1, 1),
        ];
        for &(z, x, y) in &tiles {
            let n = f64::from(1_u32 << z);
            let lon0 = f64::from(x) / n * 360.0 - 180.0;
            let lat0 = (std::f64::consts::PI * (1.0 - 2.0 * f64::from(y) / n))
                .sinh()
                .atan()
                .to_degrees();
            let span = 360.0 / n;
            let mut lines: Vec<Line> = (0..400)
                .map(|_| {
                    let (lon, lat) = (
                        lon0 + (next() * 3.0 - 1.0) * span,
                        lat0 - (next() * 3.0 - 1.0) * span * 0.5,
                    );
                    let points = 2 + (next() * 4.0) as usize;
                    line(
                        (0..points)
                            .map(|i| {
                                let d = i as f64 * span * 0.05;
                                [
                                    (lon + d).clamp(-180.0, 180.0),
                                    (lat - d * 0.7).clamp(-90.0, 90.0),
                                ]
                            })
                            .collect(),
                    )
                })
                .collect();
            // A short line across one pixel rounding boundary in the middle of the tile, so there
            // is a segment to lose at every zoom: the random lines are too long to draw at z6 and z2.
            let world = n * f64::from(TILE_SIZE);
            let at = |dx: f64| {
                let wx = f64::from(x) * f64::from(TILE_SIZE) + 256.0 + dx;
                let wy = f64::from(y) * f64::from(TILE_SIZE) + 256.0;
                let lat = (std::f64::consts::PI * (1.0 - 2.0 * wy / world))
                    .sinh()
                    .atan()
                    .to_degrees();
                [wx / world * 360.0 - 180.0, lat]
            };
            lines.push(line(vec![at(0.4), at(0.6)]));
            let near: Vec<Line> = lines
                .iter()
                .filter(|l| line_box(&l.coordinates).is_some_and(|b| box_meets_tile(b, z, x, y)))
                .cloned()
                .collect();
            assert!(
                near.len() < lines.len(),
                "{z}/{x}/{y}: some lines are skipped"
            );
            let (mut all, mut kept) = (TileSegments::new(), TileSegments::new());
            add_lines(&mut all, &lines, z, x, y);
            add_lines(&mut kept, &near, z, x, y);
            let boundary = SegmentKey {
                x1: 256,
                y1: 256,
                x2: 257,
                y2: 256,
            };
            assert!(
                all.weights().contains_key(&boundary),
                "{z}/{x}/{y}: the control draws"
            );
            assert_eq!(all.weights(), kept.weights(), "{z}/{x}/{y}");
        }
        assert_eq!(line_box(&[[f64::NAN, 1.0]]), None);
        assert_eq!(
            line_box(&[[1.0, 2.0], [-3.0, 4.0], [500.0, 0.0]]),
            Some([-3.0, 2.0, 1.0, 4.0])
        );
    }

    #[test]
    fn tiles_level_follows_zoom() {
        assert_eq!(level_for_zoom(2), 3);
        assert_eq!(level_for_zoom(9), 2);
        assert_eq!(level_for_zoom(12), 1);
        assert_eq!(level_for_zoom(16), 0);
    }
}

#[cfg(test)]
#[path = "tiles_tests.rs"]
mod work_bound_tests;
