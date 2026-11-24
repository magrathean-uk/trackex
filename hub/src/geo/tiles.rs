// SPDX-License-Identifier: Apache-2.0
// Source: tesatlas-compute (hub/compute/src/raster.rs and lib.rs, generate_tile_payload_v1)
//
// Adapted for trackex: input is the cached, zone-safe day geometry (`day_geometry`, interface 3)
// in f64 instead of cleaned f32 drives; the day geometry level for the zoom replaces the RDP and
// guard tiers; one tile is built per call; a segment is clipped to a margin around the tile so its
// pixel coordinates always fit i16; a segment across the antimeridian is not drawn (the phone's
// zone filter sees it the long way round); the per-tile budget stops accumulating at the cap.
// Projection, the tile walk, pixel rounding, duplicate weighting and the payload v1 layout are the
// donor's.

//! Route tiles: Web Mercator 512-pixel tiles of segments drawn from the per-day geometry.
//!
//! Payload v1 (little-endian): `u32` format version (1), `u32` tile count (0 or 1), then per tile
//! `u32` z, `u32` x, `u32` y, `u32` blob length and the blob: segments of four `i16` (x1, y1, x2,
//! y2) in pixels of that tile, sorted, without duplicates. Endpoints may lie outside 0..512 when a
//! segment leaves the tile (within [`CLIP_MARGIN`] pixels of it); the client clips. Every endpoint
//! is a vertex of the day geometry rounded to the tile's pixel grid, except where a long segment
//! is clipped to that margin. A segment across the antimeridian is not drawn: the phone's zone
//! filter judges the raw edge the long way round, so drawing the short hop could cross a zone it
//! never checked.

use std::collections::BTreeMap;

use super::day::Line;

/// Payload format version.
pub const FORMAT_VERSION: u32 = 1;
/// Tile edge, pixels.
pub const TILE_SIZE: u32 = 512;
/// Most segment draws accumulated for one tile, a repeat of a known segment included: the build
/// stops at this cap (the caller feeds the newest days first, so the newest routes win), so a
/// route repeated on every day costs no more than as many distinct segments.
pub const MAX_SEGMENTS_PER_TILE: usize = 200_000;
/// Pixels around the tile a drawn segment is clipped to, so every coordinate fits i16.
pub const CLIP_MARGIN: f64 = 1024.0;
/// Segments longer than this are not drawn (the donor's rule; a gap, not a route).
const MAX_RENDER_SEGMENT_METERS: f64 = 5_000.0;
const WEB_MERCATOR_MAX_LATITUDE: f64 = 85.051_128_78;
const TILE_HEADER_BYTES: usize = 8;
const TILE_DIRECTORY_BYTES: usize = 16;
const SEGMENT_BYTES: usize = 8;

/// The day geometry level drawn at zoom `z`: one 512-pixel tile pixel is about 30 m at z10 and
/// 4 m at z13 on the equator, so the level's tolerance stays under a pixel or two.
pub fn level_for_zoom(z: u8) -> u8 {
    match z {
        0..=7 => 3,
        8..=10 => 2,
        11..=12 => 1,
        _ => 0,
    }
}

/// One segment in tile pixels.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct SegmentKey {
    pub x1: i16,
    pub y1: i16,
    pub x2: i16,
    pub y2: i16,
}

/// Segment weights of one tile: how many times each segment was drawn.
pub type SegmentWeights = BTreeMap<SegmentKey, u32>;

/// The segments of one tile being built and the draws it took (repeats included), which the cap
/// bounds.
#[derive(Debug, Default)]
pub struct TileSegments {
    weights: SegmentWeights,
    drawn: usize,
}

impl TileSegments {
    pub fn new() -> Self {
        Self::default()
    }

    /// The distinct segments and their weights.
    pub fn weights(&self) -> &SegmentWeights {
        &self.weights
    }

    /// Draws taken so far, repeats included.
    pub fn drawn(&self) -> usize {
        self.drawn
    }

    /// Whether the build reached [`MAX_SEGMENTS_PER_TILE`] draws.
    pub fn is_full(&self) -> bool {
        self.drawn >= MAX_SEGMENTS_PER_TILE
    }

    pub fn into_weights(self) -> SegmentWeights {
        self.weights
    }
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

/// Adds every segment of `lines` that crosses tile `z/x/y` to `segments`, and returns false as
/// soon as the tile is full ([`MAX_SEGMENTS_PER_TILE`] draws), without reading further.
pub fn add_lines(segments: &mut TileSegments, lines: &[Line], z: u8, x: u32, y: u32) -> bool {
    let scale = f64::from(1_u32 << z) * f64::from(TILE_SIZE);
    for line in lines {
        let mut previous: Option<ProjectedPoint> = None;
        for &[lon, lat] in &line.coordinates {
            let Some((nx, ny)) = normalised(lat, lon) else {
                previous = None;
                continue;
            };
            let point = ProjectedPoint { lat, lon, nx, ny };
            if let Some(start) = previous
                && renderable_segment(start, point)
                && !add_world_segment(
                    segments,
                    (z, x, y),
                    (start.nx * scale, start.ny * scale),
                    (point.nx * scale, point.ny * scale),
                )
            {
                return false;
            }
            previous = Some(point);
        }
    }
    !segments.is_full()
}

/// The payload of tile `z/x/y` with its segments; the empty payload when there are none.
pub fn encode(z: u8, x: u32, y: u32, weights: SegmentWeights) -> Vec<u8> {
    // Accumulation stops at the cap, so the keys (sorted) are the payload.
    let selected: Vec<SegmentKey> = weights.into_keys().take(MAX_SEGMENTS_PER_TILE).collect();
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
        u32::try_from(blob_len).expect("at most 200 000 segments"),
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
    let mut out = Vec::with_capacity(TILE_HEADER_BYTES);
    push_u32(&mut out, FORMAT_VERSION);
    push_u32(&mut out, 0);
    out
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
/// draw, a repeat included, counts towards the cap; returns false when the tile is full.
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
    let mut hit = false;
    visit_crossed_tiles(start_x, start_y, end_x, end_y, z, |x, y| {
        if x == tx && y == ty {
            hit = true;
        }
    });
    if !hit {
        return true;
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
    let key = SegmentKey { x1, y1, x2, y2 };
    let w = output.weights.entry(key).or_insert(0);
    *w = w.saturating_add(1);
    output.drawn += 1;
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

fn visit_crossed_tiles(
    start_world_x: f64,
    start_world_y: f64,
    end_world_x: f64,
    end_world_y: f64,
    zoom: u8,
    mut visit: impl FnMut(u32, u32),
) {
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
    while tile_x >= 0
        && tile_x <= max_tile
        && tile_y >= 0
        && tile_y <= max_tile
        && iterations < 4096
    {
        visit(tile_x as u32, tile_y as u32);
        if tile_x == end_tile_x && tile_y == end_tile_y {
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

    #[test]
    fn tiles_stop_accumulating_at_the_cap() {
        let tile = (16u8, 100u32, 100u32);
        let (left, top) = (100.0 * 512.0, 100.0 * 512.0);
        let mut w = TileSegments::new();
        let seg = |i: usize| {
            let (a, b) = ((i % 500) as f64, (i / 500) as f64);
            ((left + a, top + b), (left + a + 1.0, top + b))
        };
        for i in 0..MAX_SEGMENTS_PER_TILE - 1 {
            let (a, b) = seg(i);
            assert!(add_world_segment(&mut w, tile, a, b));
        }
        let (a, b) = seg(MAX_SEGMENTS_PER_TILE - 1);
        assert!(
            !add_world_segment(&mut w, tile, a, b),
            "the last draw fills it"
        );
        assert_eq!(w.weights().len(), MAX_SEGMENTS_PER_TILE);
        for i in [MAX_SEGMENTS_PER_TILE + 1, 0] {
            let (a, b) = seg(i);
            assert!(!add_world_segment(&mut w, tile, a, b), "refused when full");
        }
        assert_eq!(w.drawn(), MAX_SEGMENTS_PER_TILE);
        assert_eq!(w.weights().values().max(), Some(&1));
        let payload = encode(tile.0, tile.1, tile.2, w.into_weights());
        assert_eq!(decode(&payload).unwrap().len(), MAX_SEGMENTS_PER_TILE);
    }

    #[test]
    fn tiles_repeats_count_towards_the_cap_and_the_scan_stops_there() {
        // Review input: an identical dense route repeated on every day never added a new segment,
        // so the build never saw a full tile and kept reading days. A line after the cap is not
        // read.
        let route = line(vec![[0.0, 0.0], [0.002, 0.0]]);
        let other = line(vec![[0.0, 0.001], [0.002, 0.001]]);
        let mut lines = vec![route; MAX_SEGMENTS_PER_TILE];
        lines.push(other.clone());
        let mut w = TileSegments::new();
        assert!(!add_lines(&mut w, &lines, 13, 4_096, 4_096), "full");
        assert_eq!(w.drawn(), MAX_SEGMENTS_PER_TILE);
        assert_eq!(w.weights().len(), 1, "the line after the cap was not drawn");
        assert!(!add_lines(&mut w, &[other], 13, 4_096, 4_096));
        assert_eq!(w.weights().len(), 1);
    }

    #[test]
    fn tiles_level_follows_zoom() {
        assert_eq!(level_for_zoom(2), 3);
        assert_eq!(level_for_zoom(9), 2);
        assert_eq!(level_for_zoom(12), 1);
        assert_eq!(level_for_zoom(16), 0);
    }
}
