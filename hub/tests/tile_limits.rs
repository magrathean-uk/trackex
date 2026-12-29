// SPDX-License-Identifier: Apache-2.0

//! The hard work bound of a tile build (issue #141). Synthetic data only.

use hub::geo::day::Line;
use hub::geo::tiles::{MAX_DRAWS_PER_TILE, TileSegments, add_lines, encode_v2, normalised};

const Z: u8 = 16;
/// A tile on the equator side of the map, well away from any edge.
const X: u32 = 36_000;
const Y: u32 = 32_000;

/// The coordinate at pixel `(px, py)` of tile `Z/X/Y`.
fn at(px: f64, py: f64) -> [f64; 2] {
    let world = f64::from(1_u32 << Z) * 512.0;
    let wx = f64::from(X) * 512.0 + px;
    let wy = f64::from(Y) * 512.0 + py;
    let lat = (std::f64::consts::PI * (1.0 - 2.0 * wy / world))
        .sinh()
        .atan()
        .to_degrees();
    let lon = wx / world * 360.0 - 180.0;
    let (nx, _) = normalised(lat, lon).unwrap();
    assert!((nx * world - wx).abs() < 1e-3);
    [lon, lat]
}

fn build(coordinates: &[[f64; 2]], limit: usize) -> (TileSegments, bool) {
    let mut segments = TileSegments::with_limits(MAX_DRAWS_PER_TILE, limit);
    segments.begin_day("2026-06-14");
    let line = Line {
        source: "phone".into(),
        mean_speed_mps: Some(1.4),
        coordinates: coordinates.to_vec(),
    };
    let open = add_lines(&mut segments, &[line], Z, X, Y);
    (segments, open)
}

/// Two vertices and a walk of one tile eastwards, four westwards: just below, at and above the
/// units each needs, the final edge is drawn only when all of them fit, and no unit more is taken.
#[test]
fn tiles_the_work_limit_is_a_hard_bound_in_both_directions() {
    let near = at(10.0, 100.0);
    let far = at(3.0 * 512.0 + 400.0, 110.0);
    for (line, needed) in [([near, far], 3), ([far, near], 6)] {
        for limit in [needed - 1, needed, needed + 1] {
            let (segments, open) = build(&line, limit);
            assert_eq!(segments.work(), limit.min(needed), "limit {limit}");
            assert_eq!(segments.drawn(), usize::from(limit >= needed), "{limit}");
            assert_eq!(open, limit > needed, "limit {limit}");
            assert_eq!(segments.is_full(), limit <= needed, "limit {limit}");
        }
    }
}

/// A build cut inside a walk keeps what it drew before, the same on every run.
#[test]
fn tiles_a_build_cut_inside_a_walk_keeps_the_same_partial_tile() {
    let coordinates = [
        at(10.0, 100.0),
        at(200.0, 100.0),
        at(3.0 * 512.0 + 100.0, 110.0),
    ];
    // Back again, so the last edge is walked from three tiles away.
    let back = [coordinates[2], coordinates[0]];
    let cut = || {
        let line = |c: &[[f64; 2]]| Line {
            source: "phone".into(),
            mean_speed_mps: None,
            coordinates: c.to_vec(),
        };
        // Vertex, vertex, walk, vertex, walk: 5 units. Then two vertices and 2 of the 4 visits.
        let mut segments = TileSegments::with_limits(MAX_DRAWS_PER_TILE, 9);
        segments.begin_day("2026-06-14");
        let open = add_lines(&mut segments, &[line(&coordinates), line(&back)], Z, X, Y);
        assert!(!open);
        assert_eq!((segments.work(), segments.drawn()), (9, 2));
        encode_v2(Z, X, Y, &segments)
    };
    assert_eq!(cut(), cut());
}
