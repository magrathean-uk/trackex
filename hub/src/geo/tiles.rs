// SPDX-License-Identifier: Apache-2.0
// Source: tesatlas-compute (hub/compute/src/raster.rs and lib.rs, generate_tile_payload_v1)
//
// Adapted for trackex: input is the cached, zone-safe day geometry (`day_geometry`, interface 3)
// in f64 instead of cleaned f32 drives; the day geometry level for the zoom replaces the RDP and
// guard tiers; one tile is built per call; a segment whose pixel coordinates do not fit i16 is
// left out of that tile instead of failing the payload. Projection, the antimeridian split, the
// tile walk, pixel rounding, duplicate weighting, the per-tile segment budget and the payload v1
// layout are the donor's.

//! Route tiles: Web Mercator 512-pixel tiles of segments drawn from the per-day geometry.
//!
//! Payload v1 (little-endian): `u32` format version (1), `u32` tile count (0 or 1), then per tile
//! `u32` z, `u32` x, `u32` y, `u32` blob length and the blob: segments of four `i16` (x1, y1, x2,
//! y2) in pixels of that tile, sorted, without duplicates. Endpoints may lie outside 0..512 when a
//! segment leaves the tile; the client clips. Every endpoint is a vertex of the day geometry
//! rounded to the tile's pixel grid, except where a segment crosses the antimeridian (split there).

use std::collections::BTreeMap;

use crate::store::tiles::Bounds;

use super::day::Line;

/// Payload format version.
pub const FORMAT_VERSION: u32 = 1;
/// Tile edge, pixels.
pub const TILE_SIZE: u32 = 512;
/// Most segments kept in one tile; the heaviest (most often drawn) win.
pub const MAX_SEGMENTS_PER_TILE: usize = 200_000;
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

/// The bounds of every vertex of `lines`, over all the given levels; `None` without a vertex. A
/// segment across the antimeridian widens the bounds to every longitude.
pub fn bounds_of<'a>(levels: impl IntoIterator<Item = &'a [Line]>) -> Option<Bounds> {
    let mut b: Option<Bounds> = None;
    let mut wraps = false;
    for lines in levels {
        for line in lines {
            let mut previous: Option<f64> = None;
            for &[lon, lat] in &line.coordinates {
                let Some((x, y)) = normalised(lat, lon) else {
                    previous = None;
                    continue;
                };
                if previous.is_some_and(|px| (x - px).abs() > 0.5) {
                    wraps = true;
                }
                previous = Some(x);
                b = Some(match b {
                    None => Bounds {
                        min_x: x,
                        min_y: y,
                        max_x: x,
                        max_y: y,
                    },
                    Some(b) => Bounds {
                        min_x: b.min_x.min(x),
                        min_y: b.min_y.min(y),
                        max_x: b.max_x.max(x),
                        max_y: b.max_y.max(y),
                    },
                });
            }
        }
    }
    if wraps {
        b = b.map(|b| Bounds {
            min_x: 0.0,
            max_x: 1.0,
            ..b
        });
    }
    b
}

/// Adds every segment of `lines` that crosses tile `z/x/y` to `weights`.
pub fn add_lines(weights: &mut SegmentWeights, lines: &[Line], z: u8, x: u32, y: u32) {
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
            {
                add_projected_segment(weights, (z, x, y), start, point, scale);
            }
            previous = Some(point);
        }
    }
}

/// The payload of tile `z/x/y` with its segments; the empty payload when there are none.
pub fn encode(z: u8, x: u32, y: u32, weights: SegmentWeights) -> Vec<u8> {
    let selected = budgeted_segments(weights);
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

fn budgeted_segments(weights: SegmentWeights) -> Vec<SegmentKey> {
    if weights.len() <= MAX_SEGMENTS_PER_TILE {
        return weights.into_keys().collect();
    }
    let mut weighted = weights.into_iter().collect::<Vec<_>>();
    weighted.sort_unstable_by(|(left, left_weight), (right, right_weight)| {
        right_weight.cmp(left_weight).then_with(|| left.cmp(right))
    });
    weighted.truncate(MAX_SEGMENTS_PER_TILE);
    let mut selected = weighted.into_iter().map(|(s, _)| s).collect::<Vec<_>>();
    selected.sort_unstable();
    selected
}

fn add_projected_segment(
    output: &mut SegmentWeights,
    tile: (u8, u32, u32),
    start: ProjectedPoint,
    end: ProjectedPoint,
    scale: f64,
) {
    let delta_x = end.nx - start.nx;
    if delta_x.abs() <= 0.5 {
        add_world_segment(
            output,
            tile,
            (start.nx * scale, start.ny * scale),
            (end.nx * scale, end.ny * scale),
        );
        return;
    }
    let (unwrapped_end_x, boundary_x, first_edge_x, second_edge_x) = if delta_x < 0.0 {
        (end.nx + 1.0, 1.0, scale - 0.0001, 0.0)
    } else {
        (end.nx - 1.0, 0.0, 0.0, scale - 0.0001)
    };
    let denominator = unwrapped_end_x - start.nx;
    if denominator.abs() <= f64::EPSILON {
        // Exact -180/+180 aliases share a meridian. Retain vertical motion on the starting
        // alias's edge, as the same-alias path already does.
        add_world_segment(
            output,
            tile,
            (start.nx * scale, start.ny * scale),
            (start.nx * scale, end.ny * scale),
        );
        return;
    }
    let crossing_t = ((boundary_x - start.nx) / denominator).clamp(0.0, 1.0);
    let edge_y = (start.ny + ((end.ny - start.ny) * crossing_t)) * scale;
    let (start_x, start_y) = (start.nx * scale, start.ny * scale);
    let (end_x, end_y) = (end.nx * scale, end.ny * scale);
    if (start_x - first_edge_x).abs() > f64::EPSILON || (start_y - edge_y).abs() > f64::EPSILON {
        add_world_segment(output, tile, (start_x, start_y), (first_edge_x, edge_y));
    }
    if (second_edge_x - end_x).abs() > f64::EPSILON || (edge_y - end_y).abs() > f64::EPSILON {
        add_world_segment(output, tile, (second_edge_x, edge_y), (end_x, end_y));
    }
}

/// Adds the segment to the target tile when the donor's tile walk visits that tile. A cheap
/// rectangle test first skips segments nowhere near it.
fn add_world_segment(
    output: &mut SegmentWeights,
    (z, tx, ty): (u8, u32, u32),
    (start_x, start_y): (f64, f64),
    (end_x, end_y): (f64, f64),
) {
    let size = f64::from(TILE_SIZE);
    let (left, top) = (f64::from(tx) * size, f64::from(ty) * size);
    if start_x.max(end_x) < left - 1.0
        || start_x.min(end_x) > left + size + 1.0
        || start_y.max(end_y) < top - 1.0
        || start_y.min(end_y) > top + size + 1.0
    {
        return;
    }
    let mut hit = false;
    visit_crossed_tiles(start_x, start_y, end_x, end_y, z, |x, y| {
        if x == tx && y == ty {
            hit = true;
        }
    });
    if !hit {
        return;
    }
    let start = world_to_tile_pixel(start_x, start_y, tx, ty);
    let end = world_to_tile_pixel(end_x, end_y, tx, ty);
    if start == end {
        return;
    }
    let (Ok(x1), Ok(y1), Ok(x2), Ok(y2)) = (
        i16::try_from(start.0),
        i16::try_from(start.1),
        i16::try_from(end.0),
        i16::try_from(end.1),
    ) else {
        return;
    };
    let w = output.entry(SegmentKey { x1, y1, x2, y2 }).or_insert(0);
    *w = w.saturating_add(1);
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

#[inline]
fn renderable_segment(start: ProjectedPoint, end: ProjectedPoint) -> bool {
    const LAT_M: f64 = 111_320.0;
    let cosine = start.lat.to_radians().cos();
    let dy = (end.lat - start.lat) * LAT_M;
    let dx = wrapped_longitude_delta(end.lon - start.lon) * LAT_M * cosine;
    dy * dy + dx * dx < MAX_RENDER_SEGMENT_METERS * MAX_RENDER_SEGMENT_METERS
}

#[inline]
fn valid_coordinate(lat: f64, lon: f64) -> bool {
    lat.is_finite()
        && lon.is_finite()
        && (-90.0..=90.0).contains(&lat)
        && (-180.0..=180.0).contains(&lon)
        && !(lat == 0.0 && lon == 0.0)
}

#[inline]
fn wrapped_longitude_delta(delta: f64) -> f64 {
    (delta + 180.0).rem_euclid(360.0) - 180.0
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
        let mut w = SegmentWeights::new();
        add_lines(&mut w, std::slice::from_ref(&l), z, x, y);
        add_lines(&mut w, std::slice::from_ref(&l), z, x, y);
        assert!(!w.is_empty());
        assert!(w.values().all(|&n| n == 2), "a repeated line weighs twice");
        let payload = encode(z, x, y, w.clone());
        assert_eq!(&payload[..8], &[1, 0, 0, 0, 1, 0, 0, 0]);
        let segments = decode(&payload).unwrap();
        assert_eq!(segments, w.keys().copied().collect::<Vec<_>>());
        // A tile far away holds nothing, and the empty payload is the header alone.
        let mut far = SegmentWeights::new();
        add_lines(&mut far, &[l], z, x + 5, y);
        assert!(far.is_empty());
        assert_eq!(encode(z, x + 5, y, far), empty_payload());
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
            let mut w = SegmentWeights::new();
            add_lines(&mut w, std::slice::from_ref(&l), z, x, y);
            assert!(!w.is_empty(), "z{z}");
            let vertices: Vec<(i32, i32)> = coords
                .iter()
                .map(|&[lon, lat]| {
                    let (nx, ny) = normalised(lat, lon).unwrap();
                    tile_pixel(nx, ny, z, x, y)
                })
                .collect();
            for s in w.keys() {
                for p in [(s.x1, s.y1), (s.x2, s.y2)] {
                    let p = (i32::from(p.0), i32::from(p.1));
                    assert!(vertices.contains(&p), "z{z}: {p:?} is not a vertex");
                }
            }
        }
    }

    #[test]
    fn tiles_skip_long_jumps_and_split_at_the_antimeridian() {
        // A 10 km jump is a gap, not a route.
        let jump = line(vec![[10.0, 50.0], [10.14, 50.0]]);
        let z = 8;
        let (x, y) = tile_of(50.0, 10.0, z);
        let mut w = SegmentWeights::new();
        add_lines(&mut w, &[jump], z, x, y);
        assert!(w.is_empty());
        // A short hop across the antimeridian widens the bounds to every longitude and draws a
        // piece on each side.
        let hop = line(vec![[179.99, 10.0], [-179.99, 10.0]]);
        let b = bounds_of([std::slice::from_ref(&hop)]).unwrap();
        assert_eq!((b.min_x, b.max_x), (0.0, 1.0));
        let n = 1u32 << z;
        let (_, ty) = tile_of(10.0, 179.99, z);
        for tx in [0, n - 1] {
            let mut w = SegmentWeights::new();
            add_lines(&mut w, std::slice::from_ref(&hop), z, tx, ty);
            assert_eq!(w.len(), 1, "tile {tx}");
        }
    }

    #[test]
    fn tiles_budget_keeps_the_heaviest_segments() {
        let mut w = SegmentWeights::new();
        for i in 0..(MAX_SEGMENTS_PER_TILE as i32 + 10) {
            let k = SegmentKey {
                x1: (i % 30_000) as i16,
                y1: (i / 30_000) as i16,
                x2: 0,
                y2: 0,
            };
            w.insert(k, if i < 5 { 9 } else { 1 });
        }
        let kept = budgeted_segments(w);
        assert_eq!(kept.len(), MAX_SEGMENTS_PER_TILE);
        assert!(kept.windows(2).all(|p| p[0] < p[1]));
        for i in 0..5 {
            assert!(kept.contains(&SegmentKey {
                x1: i,
                y1: 0,
                x2: 0,
                y2: 0
            }));
        }
    }

    #[test]
    fn tiles_level_follows_zoom() {
        assert_eq!(level_for_zoom(2), 3);
        assert_eq!(level_for_zoom(9), 2);
        assert_eq!(level_for_zoom(12), 1);
        assert_eq!(level_for_zoom(16), 0);
    }
}
