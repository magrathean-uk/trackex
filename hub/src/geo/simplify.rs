//! Interface 3 rule 6: Douglas-Peucker per segment with forced vertices.

use crate::store::points::NewPoint;

use super::{
    EARTH_RADIUS_M, MAX_CHORD_M, MAX_CIRCLE_RADIUS_M, haversine_m, point_segment_distance,
    unwrapped,
};

/// Forced vertex spacing in points (index within the segment a multiple of it): a dense day of
/// poor splits then costs at most this many distances per point instead of the day's length.
pub const MAX_STRETCH_POINTS: usize = 256;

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

/// As [`simplify`], with the number of point-to-chord distances it measured.
fn simplify_counted(points: &[NewPoint], seg: &[usize], tolerance_m: f64) -> (Vec<usize>, u64) {
    let n = seg.len();
    if n <= 2 {
        return (seg.to_vec(), 0);
    }
    let mut checks = 0_u64;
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
        for (k, &p) in xy.iter().enumerate().take(xy.len() - 1).skip(1) {
            checks += 1;
            let d = point_segment_distance(p, a, b);
            if d > best {
                best = d;
                best_k = Some(lo + k);
            }
        }
        let (first, last) = (&points[window[0]], &points[window[window.len() - 1]]);
        let split = match best_k {
            Some(k) if best > tolerance_m => Some(k),
            // A chord the tiles would not draw splits at the stretch's middle point, so a
            // continuous route never turns into one.
            _ if haversine_m(first.lat, first.lon, last.lat, last.lon) > MAX_CHORD_M => {
                Some((lo + hi) / 2)
            }
            _ => None,
        };
        if let Some(k) = split {
            kept[k] = true;
            stack.push((lo, k));
            stack.push((k, hi));
        }
    }
    let out = (0..n).filter(|&k| kept[k]).map(|k| seg[k]).collect();
    (out, checks)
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
        let (kept, checks) = simplify_counted(&pts, &seg, 2.0);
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
}
