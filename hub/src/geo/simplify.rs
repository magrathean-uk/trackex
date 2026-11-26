//! Interface 3 rule 6: Douglas-Peucker per segment with forced vertices.

use crate::store::points::NewPoint;

use super::{point_segment_distance, project};

/// Simplifies one segment (indices into `points`) at `tolerance_m` and returns the kept indices
/// in order. The segment is projected around its first point; both endpoints and every `keep`
/// point are forced vertices; between consecutive forced vertices Douglas-Peucker splits at the
/// point of greatest distance from the chord when that distance is strictly greater than the
/// tolerance, the lowest index winning a tie. The output is a subset of the segment.
pub fn simplify(points: &[NewPoint], seg: &[usize], tolerance_m: f64) -> Vec<usize> {
    let n = seg.len();
    if n <= 2 {
        return seg.to_vec();
    }
    let origin = &points[seg[0]];
    let xy: Vec<(f64, f64)> = seg
        .iter()
        .map(|&i| project(origin.lat, origin.lon, points[i].lat, points[i].lon))
        .collect();
    let mut kept = vec![false; n];
    kept[0] = true;
    kept[n - 1] = true;
    for (k, &i) in seg.iter().enumerate() {
        if points[i].keep {
            kept[k] = true;
        }
    }
    let forced: Vec<usize> = (0..n).filter(|&k| kept[k]).collect();
    let mut stack: Vec<(usize, usize)> = forced.windows(2).map(|w| (w[0], w[1])).collect();
    while let Some((lo, hi)) = stack.pop() {
        let mut best = -1.0;
        let mut best_k = None;
        for (k, &p) in xy.iter().enumerate().take(hi).skip(lo + 1) {
            let d = point_segment_distance(p, xy[lo], xy[hi]);
            if d > best {
                best = d;
                best_k = Some(k);
            }
        }
        if let Some(k) = best_k
            && best > tolerance_m
        {
            kept[k] = true;
            stack.push((lo, k));
            stack.push((k, hi));
        }
    }
    (0..n).filter(|&k| kept[k]).map(|k| seg[k]).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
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
}
