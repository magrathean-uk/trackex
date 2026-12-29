//! Interface 3 rule 6: Douglas-Peucker per segment with forced vertices.

use crate::store::points::NewPoint;

use super::{
    EARTH_RADIUS_M, MAX_CHORD_M, MAX_CIRCLE_RADIUS_M, TOLERANCES_M, haversine_m,
    point_segment_distance, unwrapped,
};

/// Forced vertex spacing in points (index within the segment a multiple of it): a dense day of
/// poor splits then costs at most this many distances per point instead of the day's length.
pub const MAX_STRETCH_POINTS: usize = 256;

/// Longest chord of levels 0 to 3, metres (M6): a longer chord splits at its stretch's middle
/// point, so a coarse level keeps a vertex along a long gentle curve that each chord would
/// otherwise flatten. Level 0 and level 3 keep [`MAX_CHORD_M`].
pub const MAX_HOP_M: [f64; 4] = [MAX_CHORD_M, 1_000.0, 2_000.0, MAX_CHORD_M];

/// Sharpest turn, degrees, a level drops at a point off a chord (M6): the coarse levels keep the
/// farthest sharper corner although it lies within their tolerance, so they never cut across a
/// junction or a hairpin. Level 0 guards nothing (its tolerance is 2 m).
pub const MAX_DROPPED_TURN_DEG: [f64; 4] = [180.0, 60.0, 60.0, 60.0];

/// The curve guard only looks at a point at least this fraction of the tolerance off its chord,
/// so GPS jitter, which turns sharply but stays close, does not keep vertices.
pub const CURVE_GUARD_FLOOR: f64 = 0.5;

/// The guards one simplification applies beside its tolerance.
#[derive(Clone, Copy, Debug)]
struct Guards {
    max_hop_m: f64,
    max_turn_rad: f64,
}

/// [`simplify`] at day geometry `level` (0 to 3): its tolerance from [`TOLERANCES_M`], with that
/// level's hop and curve guards. Every point dropped still lies within the tolerance of its chord;
/// the guards only keep more vertices.
pub fn simplify_level(points: &[NewPoint], seg: &[usize], level: u8) -> Vec<usize> {
    let l = usize::from(level.min(3));
    let guards = Guards {
        max_hop_m: MAX_HOP_M[l],
        max_turn_rad: MAX_DROPPED_TURN_DEG[l].to_radians(),
    };
    simplify_guarded(points, seg, TOLERANCES_M[l], guards).0
}

/// Simplifies one segment (indices into `points`) at `tolerance_m` and returns the kept indices
/// in order. Both endpoints, every `keep` point, every [`MAX_STRETCH_POINTS`]-th point and both
/// ends of a raw edge across the antimeridian are forced vertices; between consecutive forced
/// vertices Douglas-Peucker splits at the point of greatest distance from the chord when
/// that distance is strictly greater than the tolerance, the lowest index winning a tie, and
/// otherwise at the stretch's middle point when the chord is longer than [`MAX_CHORD_M`]. The
/// output is a subset of the segment.
///
/// Each chord is measured in [`window_projection`] of its own stretch, never shorter than in the
/// projection around any circle the chord could enter, so a point dropped here is within the
/// tolerance of the chord in the projection the purge and zone gaps use too (rule 7).
pub fn simplify(points: &[NewPoint], seg: &[usize], tolerance_m: f64) -> Vec<usize> {
    simplify_counted(points, seg, tolerance_m).0
}

/// What one simplification measured.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
#[cfg_attr(not(test), allow(dead_code))]
struct Work {
    /// Point-to-chord distances.
    distances: u64,
    /// Turns weighed by the curve guard.
    turns: u64,
    /// Chord lengths weighed by the hop guard.
    chords: u64,
}

/// As [`simplify`], with what it measured.
fn simplify_counted(points: &[NewPoint], seg: &[usize], tolerance_m: f64) -> (Vec<usize>, Work) {
    let guards = Guards {
        max_hop_m: MAX_CHORD_M,
        max_turn_rad: std::f64::consts::PI,
    };
    simplify_guarded(points, seg, tolerance_m, guards)
}

/// The turn, radians, of the path `a`-`p`-`b` at `p`; zero when a leg has no length.
fn turn_at(a: (f64, f64), p: (f64, f64), b: (f64, f64)) -> f64 {
    let (u, v) = ((p.0 - a.0, p.1 - a.1), (b.0 - p.0, b.1 - p.1));
    let (lu, lv) = (u.0.hypot(u.1), v.0.hypot(v.1));
    if lu == 0.0 || lv == 0.0 {
        return 0.0;
    }
    ((u.0 * v.0 + u.1 * v.1) / (lu * lv))
        .clamp(-1.0, 1.0)
        .acos()
}

fn simplify_guarded(
    points: &[NewPoint],
    seg: &[usize],
    tolerance_m: f64,
    guards: Guards,
) -> (Vec<usize>, Work) {
    let n = seg.len();
    let mut work = Work::default();
    if n <= 2 {
        return (seg.to_vec(), work);
    }
    // No turn exceeds half a circle, so a guard that allows that much never keeps a corner.
    let guards_turns = guards.max_turn_rad < std::f64::consts::PI;
    let mut kept = vec![false; n];
    kept[0] = true;
    kept[n - 1] = true;
    for (k, &i) in seg.iter().enumerate() {
        // Every MAX_STRETCH_POINTS-th point is forced too, which bounds the work of one stretch:
        // Douglas-Peucker is quadratic in a stretch when each pass splits off one point.
        if points[i].keep || k % MAX_STRETCH_POINTS == 0 {
            kept[k] = true;
        }
        // Both ends of a raw edge across the antimeridian stay: the tiles never draw an edge
        // across it, so these are where each approach ends on the map.
        if k + 1 < n && crosses_antimeridian(&points[i], &points[seg[k + 1]]) {
            kept[k] = true;
            kept[k + 1] = true;
        }
    }
    let forced: Vec<usize> = (0..n).filter(|&k| kept[k]).collect();
    let mut stack: Vec<(usize, usize)> = forced.windows(2).map(|w| (w[0], w[1])).collect();
    while let Some((lo, hi)) = stack.pop() {
        if hi - lo < 2 {
            continue;
        }
        let window = &seg[lo..=hi];
        let xy = window_projection(points, window);
        let (a, b) = (xy[0], xy[xy.len() - 1]);
        let mut best = -1.0;
        let mut best_k = None;
        // The farthest point the curve guard keeps: every point at least the floor off the chord
        // that turns sharper than the level allows qualifies, not only the farthest point.
        let mut corner = -1.0;
        let mut corner_k = None;
        for (k, &p) in xy.iter().enumerate().take(xy.len() - 1).skip(1) {
            work.distances += 1;
            let d = point_segment_distance(p, a, b);
            if d > best {
                best = d;
                best_k = Some(lo + k);
            }
            // Once a point is over the tolerance it decides the split, and no corner can.
            if guards_turns
                && best <= tolerance_m
                && d > corner
                && d > tolerance_m * CURVE_GUARD_FLOOR
            {
                work.turns += 1;
                if turn_at(a, p, b) > guards.max_turn_rad {
                    corner = d;
                    corner_k = Some(lo + k);
                }
            }
        }
        let split = match best_k {
            Some(k) if best > tolerance_m => Some(k),
            // A sharp corner within the tolerance stays (the coarse levels' curve guard).
            _ if corner_k.is_some() => corner_k,
            // A chord the tiles would not draw, or longer than the level's hop, splits at the
            // stretch's middle point, so a continuous route never turns into one.
            _ => {
                work.chords += 1;
                let (first, last) = (&points[window[0]], &points[window[window.len() - 1]]);
                let chord = haversine_m(first.lat, first.lon, last.lat, last.lon);
                (chord > MAX_CHORD_M || chord > guards.max_hop_m).then_some((lo + hi) / 2)
            }
        };
        if let Some(k) = split {
            kept[k] = true;
            stack.push((lo, k));
            stack.push((k, hi));
        }
    }
    let out = (0..n).filter(|&k| kept[k]).map(|k| seg[k]).collect();
    (out, work)
}

/// Whether the raw edge `a`-`b` crosses the antimeridian: its stored longitudes lie more than half
/// a world apart, the test the tile builder uses to leave such an edge undrawn.
fn crosses_antimeridian(a: &NewPoint, b: &NewPoint) -> bool {
    (b.lon - a.lon).abs() > 180.0
}

/// The planar metres one Douglas-Peucker step measures a stretch of a segment in: equirectangular
/// around its first point, with east-west metres scaled at the stretch's smallest absolute
/// latitude moved `MAX_CIRCLE_RADIUS_M` towards the equator. The centre of a circle the stretch can
/// enter is no closer to the equator than that bound, and projections centred elsewhere differ
/// only in that east-west scale, so distances here are never shorter than around such a circle.
pub fn window_projection(points: &[NewPoint], window: &[usize]) -> Vec<(f64, f64)> {
    let (mut south, mut north) = (f64::INFINITY, f64::NEG_INFINITY);
    for &i in window {
        south = south.min(points[i].lat);
        north = north.max(points[i].lat);
    }
    let nearest = if south <= 0.0 && north >= 0.0 {
        0.0
    } else {
        south.abs().min(north.abs()).to_radians()
    };
    let x_scale = EARTH_RADIUS_M
        * (nearest - MAX_CIRCLE_RADIUS_M / EARTH_RADIUS_M)
            .max(0.0)
            .cos();
    let origin = &points[window[0]];
    let (lat0, lon0) = (origin.lat, origin.lon);
    // Each point is placed the short way from the one before, so a stretch across the
    // antimeridian stays as continuous as it was walked.
    let mut lon = lon0;
    window
        .iter()
        .map(|&i| {
            let p = &points[i];
            lon = unwrapped(p.lon, lon);
            (
                (lon - lon0).to_radians() * x_scale,
                (p.lat - lat0).to_radians() * EARTH_RADIUS_M,
            )
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::geo::{TOLERANCES_M, edge_circle_gap, project};
    use crate::store::points::Source;

    fn at(x_m: f64, y_m: f64, keep: bool) -> NewPoint {
        let (lat0, lon0) = (50.0_f64, 10.0_f64);
        let r = super::super::EARTH_RADIUS_M;
        NewPoint {
            device_id: "d".into(),
            ts_ms: 0,
            utc_offset_min: 0,
            lat: lat0 + (y_m / r).to_degrees(),
            lon: lon0 + (x_m / (r * lat0.to_radians().cos())).to_degrees(),
            altitude: None,
            horizontal_accuracy: 5.0,
            speed: 1.0,
            course: -1.0,
            source: Source::Phone,
            event: None,
            synthetic: false,
            break_before: false,
            keep,
            import_run: None,
        }
    }

    #[test]
    fn history_simplify_keeps_endpoints_keep_points_and_splits_above_tolerance() {
        let pts = vec![
            at(0.0, 0.0, false),
            at(100.0, 1.0, false),
            at(200.0, 30.0, false),
            at(300.0, 0.5, true),
            at(400.0, 0.0, false),
            at(500.0, 0.0, false),
        ];
        let seg: Vec<usize> = (0..pts.len()).collect();
        assert_eq!(simplify(&pts, &seg, 2.0), vec![0, 1, 2, 3, 5]);
        assert_eq!(simplify(&pts, &seg, 25.0), vec![0, 2, 3, 5]);
        assert_eq!(simplify(&pts, &seg, 60.0), vec![0, 3, 5]);
        // A distance equal to the tolerance does not split.
        let flat = vec![
            at(0.0, 0.0, false),
            at(50.0, 8.0, false),
            at(100.0, 0.0, false),
        ];
        let xy: Vec<(f64, f64)> = flat
            .iter()
            .map(|p| project(50.0, 10.0, p.lat, p.lon))
            .collect();
        let d = point_segment_distance(xy[1], xy[0], xy[2]);
        assert_eq!(simplify(&flat, &[0, 1, 2], d), vec![0, 2]);
        assert_eq!(simplify(&flat, &[0, 1, 2], d - 1e-9), vec![0, 1, 2]);
    }

    #[test]
    fn history_simplify_tie_takes_the_lowest_index() {
        let pts = vec![
            at(0.0, 0.0, false),
            at(100.0, 10.0, false),
            at(200.0, 10.0, false),
            at(300.0, 0.0, false),
        ];
        // Both inner points are 10 m off the chord; the first one wins and the second is then
        // 5 m from its new chord, under the 8 m tolerance.
        assert_eq!(simplify(&pts, &[0, 1, 2, 3], 8.0), vec![0, 1, 3]);
    }

    /// Issue #122: a flight south along one meridian from 80 degrees north, then a bend 130 m east
    /// around a circle of 50 m at 50 degrees north. No raw edge comes within the keep margin, so no
    /// point is forced; measured around the segment's start the bend is 35 m off the chord, but
    /// around the circle it is 130 m, and dropping it draws the chord through the circle.
    #[test]
    fn history_simplify_keeps_a_bend_round_a_circle_far_south_of_the_segment_start() {
        let mut pts: Vec<NewPoint> = (1..=220)
            .rev()
            .map(|k| at(0.0, f64::from(k) * 15_000.0, false))
            .collect();
        pts.extend([
            at(0.0, 300.0, false),
            at(130.0, 0.0, false),
            at(0.0, -300.0, false),
            at(0.0, -15_000.0, false),
        ]);
        let centre = (50.0, 10.0);
        let radius = 50.0;
        let gap = |a: &NewPoint, b: &NewPoint| {
            edge_circle_gap((a.lat, a.lon), (b.lat, b.lon), centre, radius)
        };
        assert!(pts.windows(2).all(|w| gap(&w[0], &w[1]) > 60.0));
        let seg: Vec<usize> = (0..pts.len()).collect();
        for tolerance in TOLERANCES_M {
            let line = simplify(&pts, &seg, tolerance);
            for w in line.windows(2) {
                let g = gap(&pts[w[0]], &pts[w[1]]);
                assert!(g > 0.0, "tolerance {tolerance}: chord enters by {g} m");
            }
        }
    }

    /// The window projection never measures shorter than the projection around a circle whose rim
    /// a chord of the window can reach.
    #[test]
    fn history_window_projection_is_never_shorter_than_a_circle_projection() {
        let pts = [
            at(0.0, 0.0, false),
            at(400.0, 9_000.0, false),
            at(-300.0, -2_000.0, false),
        ];
        let window = [0, 1, 2];
        let xy = window_projection(&pts, &window);
        // A circle centre up to MAX_CIRCLE_RADIUS_M south of the southernmost point.
        for south_m in [0.0, 2_500.0, 5_000.0] {
            let c = at(0.0, -2_000.0 - south_m, false);
            let around = |i: usize| project(c.lat, c.lon, pts[i].lat, pts[i].lon);
            for (i, j) in [(0, 1), (1, 2), (0, 2)] {
                let mine = (xy[i].0 - xy[j].0).hypot(xy[i].1 - xy[j].1);
                let theirs = (around(i).0 - around(j).0).hypot(around(i).1 - around(j).1);
                assert!(mine >= theirs, "{mine} < {theirs}");
            }
        }
    }

    /// Issue #125: lateral deviations that alternate and shrink along a dense track make every
    /// pass split off one point, so the work grew with the square of the day's length.
    #[test]
    fn history_simplify_work_is_bounded_on_an_alternating_track() {
        let n = 20_000;
        let pts: Vec<NewPoint> = (0..n)
            .map(|i| {
                let side = if i % 2 == 0 { 1.0 } else { -1.0 };
                at(i as f64, side * (10.0 + (n - i) as f64 * 1e-3), false)
            })
            .collect();
        let seg: Vec<usize> = (0..n).collect();
        let (kept, work) = simplify_counted(&pts, &seg, 2.0);
        let checks = work.distances;
        assert!(
            checks <= (n * MAX_STRETCH_POINTS) as u64,
            "{checks} distance checks"
        );
        // Rule 7 still holds: every dropped point lies within the tolerance of its chord.
        for w in kept.windows(2) {
            let window: Vec<usize> = (w[0]..=w[1]).collect();
            let xy = window_projection(&pts, &window);
            for &p in &xy[1..xy.len() - 1] {
                assert!(point_segment_distance(p, xy[0], xy[xy.len() - 1]) <= 2.0);
            }
        }
    }

    /// Every point of `seg` within `tolerance` (plus rounding) of the simplified line `kept`, both
    /// measured around the segment's first point.
    fn within(pts: &[NewPoint], kept: &[[f64; 2]], tolerance: f64) -> bool {
        let o = &pts[0];
        let xy = |lat: f64, lon: f64| project(o.lat, o.lon, lat, lon);
        pts.iter().all(|p| {
            let q = xy(p.lat, p.lon);
            kept.windows(2).any(|w| {
                let (a, b) = (xy(w[0][1], w[0][0]), xy(w[1][1], w[1][0]));
                point_segment_distance(q, a, b) <= tolerance * 1.01
            })
        })
    }

    fn lines_at(pts: &[NewPoint], level: u8) -> Vec<[f64; 2]> {
        let lines =
            crate::geo::day::day_lines(pts, &crate::geo::gaps::DeletedGaps::default(), level);
        assert_eq!(lines.len(), 1, "level {level}");
        lines[0].coordinates.clone()
    }

    /// M6: a coarse level does not cut a sharp corner whose apex lies just inside its tolerance:
    /// 80 m east, then 80 m north, a fix every 10 m. The apex is 56.6 m off the chord, under the
    /// 60 m of level 3, yet the line turns a right angle there. Every level keeps it, and the
    /// line stays within the level's tolerance of every fix.
    #[test]
    fn history_simplify_coarse_levels_keep_a_sharp_corner() {
        let mut pts: Vec<NewPoint> = (0..=8)
            .map(|k| at(f64::from(k) * 10.0, 0.0, false))
            .collect();
        pts.extend((1..=8).map(|k| at(80.0, f64::from(k) * 10.0, false)));
        for (k, p) in pts.iter_mut().enumerate() {
            p.ts_ms = k as i64 * 5_000;
        }
        let apex = [pts[8].lon, pts[8].lat];
        for level in 0..4u8 {
            let line = lines_at(&pts, level);
            assert!(
                line.contains(&apex),
                "level {level} cut the corner: {line:?}"
            );
            assert!(
                within(&pts, &line, TOLERANCES_M[usize::from(level)]),
                "level {level}"
            );
        }
    }

    /// M6: the curve guard weighs every dropped point that qualifies, not only the farthest: at
    /// level 3 (60 m) a gentle bulge 55 m off the chord turns 31 degrees, while a sharp corner
    /// 40 m off it turns 69 degrees. The corner stays although the bulge is farther.
    #[test]
    fn history_simplify_curve_guard_keeps_a_closer_sharp_corner() {
        let mut pts = vec![
            at(0.0, 0.0, false),
            at(200.0, 55.0, false),
            at(380.0, 40.0, false),
            at(400.0, 0.0, false),
        ];
        for (k, p) in pts.iter_mut().enumerate() {
            p.ts_ms = k as i64 * 30_000;
        }
        let corner = [pts[2].lon, pts[2].lat];
        let line = lines_at(&pts, 3);
        assert!(line.contains(&corner), "level 3 cut the corner: {line:?}");
        assert!(within(&pts, &line, TOLERANCES_M[3]));
    }

    /// M6: a coarse level's hops stay short: a straight 12 km drive, a fix every 100 m, keeps a
    /// vertex at least every 1 km at level 1, 2 km at level 2 and 4 km at level 3, and the line
    /// stays within the level's tolerance of every fix.
    #[test]
    fn history_simplify_coarse_levels_cap_the_hop() {
        let mut pts: Vec<NewPoint> = (0..=120)
            .map(|k| at(f64::from(k) * 100.0, 0.0, false))
            .collect();
        for (k, p) in pts.iter_mut().enumerate() {
            p.ts_ms = k as i64 * 5_000;
        }
        for (level, hop) in [(1u8, 1_000.0), (2, 2_000.0), (3, 4_000.0)] {
            let line = lines_at(&pts, level);
            for w in line.windows(2) {
                let d = haversine_m(w[0][1], w[0][0], w[1][1], w[1][0]);
                assert!(d <= hop + 1e-6, "level {level}: hop of {d} m");
            }
            assert!(
                within(&pts, &line, TOLERANCES_M[usize::from(level)]),
                "level {level}"
            );
        }
    }

    /// Next to the antimeridian the two ends of the crossing edge stay and the straight stretches
    /// either side simplify as usual.
    #[test]
    fn history_simplify_keeps_both_ends_of_an_antimeridian_crossing() {
        let p = |lon: f64| NewPoint {
            lat: 0.0,
            lon,
            ..at(0.0, 0.0, false)
        };
        let pts = [
            p(179.997),
            p(179.998),
            p(179.999),
            p(-179.999),
            p(-179.998),
            p(-179.997),
        ];
        assert_eq!(simplify(&pts, &[0, 1, 2, 3, 4, 5], 2.0), [0, 2, 3, 5]);
    }

    /// The simplification as it was, every turn weighed and every chord measured: the reference
    /// for the indices kept.
    fn reference(points: &[NewPoint], seg: &[usize], tolerance: f64, g: Guards) -> Vec<usize> {
        let n = seg.len();
        if n <= 2 {
            return seg.to_vec();
        }
        let mut kept: Vec<bool> = (0..n)
            .map(|k| k == n - 1 || points[seg[k]].keep || k % MAX_STRETCH_POINTS == 0)
            .collect();
        for k in 0..n - 1 {
            if crosses_antimeridian(&points[seg[k]], &points[seg[k + 1]]) {
                kept[k] = true;
                kept[k + 1] = true;
            }
        }
        let forced: Vec<usize> = (0..n).filter(|&k| kept[k]).collect();
        let mut stack: Vec<(usize, usize)> = forced.windows(2).map(|w| (w[0], w[1])).collect();
        while let Some((lo, hi)) = stack.pop() {
            if hi - lo < 2 {
                continue;
            }
            let xy = window_projection(points, &seg[lo..=hi]);
            let (a, b) = (xy[0], xy[xy.len() - 1]);
            let (mut best, mut best_k) = (-1.0, None);
            let (mut corner, mut corner_k) = (-1.0, None);
            for (k, &p) in xy.iter().enumerate().take(xy.len() - 1).skip(1) {
                let d = point_segment_distance(p, a, b);
                if d > best {
                    (best, best_k) = (d, Some(lo + k));
                }
                if d > corner
                    && d > tolerance * CURVE_GUARD_FLOOR
                    && turn_at(a, p, b) > g.max_turn_rad
                {
                    (corner, corner_k) = (d, Some(lo + k));
                }
            }
            let (first, last) = (&points[seg[lo]], &points[seg[hi]]);
            let chord = haversine_m(first.lat, first.lon, last.lat, last.lon);
            let split = match best_k {
                Some(k) if best > tolerance => Some(k),
                _ if corner_k.is_some() => corner_k,
                _ if chord > MAX_CHORD_M || chord > g.max_hop_m => Some((lo + hi) / 2),
                _ => None,
            };
            if let Some(k) = split {
                kept[k] = true;
                stack.push((lo, k));
                stack.push((k, hi));
            }
        }
        (0..n).filter(|&k| kept[k]).map(|k| seg[k]).collect()
    }

    /// Issue #138: skipping guards that cannot affect a split keeps the very same indices at every
    /// level, over forced points, ties, long hops, the antimeridian and sharp corners.
    #[test]
    fn history_simplify_skipped_guards_keep_the_same_indices() {
        let track = |xy: &[(f64, f64)]| -> Vec<NewPoint> {
            xy.iter().map(|&(x, y)| at(x, y, false)).collect()
        };
        let mut forced: Vec<NewPoint> = (0..1_025)
            .map(|i| {
                let f = f64::from(i);
                at(
                    f * 12.0,
                    90.0 * (f / 30.0).sin() + 3.0 * (f * 1.7).sin(),
                    false,
                )
            })
            .collect();
        forced[7].keep = true;
        forced[600].keep = true;
        let straight: Vec<NewPoint> = (0..400)
            .map(|i| at(f64::from(i) * 50.0, 0.0, false))
            .collect();
        let ties = track(&[(0.0, 0.0), (100.0, 10.0), (200.0, 10.0), (300.0, 0.0)]);
        let hops = track(&[
            (0.0, 0.0),
            (900.0, 0.0),
            (1_800.0, 1.0),
            (4_500.0, 0.0),
            (9_000.0, 0.0),
        ]);
        let corner = track(&[(0.0, 0.0), (200.0, 55.0), (380.0, 40.0), (400.0, 0.0)]);
        // Over the tolerance early, with sharp corners both before and after that point.
        let zigzag: Vec<NewPoint> = (0..600)
            .map(|i| {
                let side = [0.0, 6.0, -20.0, 45.0, -70.0][i % 5];
                at(i as f64 * 15.0, side, false)
            })
            .collect();
        let seam: Vec<NewPoint> = [179.997, 179.998, 179.999, -179.999, -179.998, -179.997]
            .into_iter()
            .map(|lon| NewPoint {
                lat: 0.0,
                lon,
                ..at(0.0, 0.0, false)
            })
            .collect();
        for (name, pts) in [
            ("forced", forced),
            ("straight", straight),
            ("ties", ties),
            ("hops", hops),
            ("corner", corner),
            ("zigzag", zigzag),
            ("seam", seam),
        ] {
            let seg: Vec<usize> = (0..pts.len()).collect();
            for l in 0..4 {
                let guards = Guards {
                    max_hop_m: MAX_HOP_M[l],
                    max_turn_rad: MAX_DROPPED_TURN_DEG[l].to_radians(),
                };
                let (kept, work) = simplify_guarded(&pts, &seg, TOLERANCES_M[l], guards);
                assert_eq!(
                    kept,
                    reference(&pts, &seg, TOLERANCES_M[l], guards),
                    "{name}, level {l}"
                );
                if l == 0 {
                    assert_eq!(work.turns, 0, "{name}: level 0 guards no corner");
                }
            }
        }
    }

    /// A chord is measured only for a stretch that no point splits, and a turn only while no
    /// point is over the tolerance.
    #[test]
    fn history_simplify_measures_only_what_can_split() {
        // The one inner point is far over every tolerance: its stretch needs neither guard.
        let pts = [
            at(0.0, 0.0, false),
            at(100.0, 200.0, false),
            at(200.0, 0.0, false),
        ];
        let guards = Guards {
            max_hop_m: MAX_HOP_M[3],
            max_turn_rad: MAX_DROPPED_TURN_DEG[3].to_radians(),
        };
        let (kept, work) = simplify_guarded(&pts, &[0, 1, 2], TOLERANCES_M[3], guards);
        assert_eq!(kept, [0, 1, 2]);
        assert_eq!(
            work,
            Work {
                distances: 1,
                turns: 0,
                chords: 0
            }
        );
    }
}
