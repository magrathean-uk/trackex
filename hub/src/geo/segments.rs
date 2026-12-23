//! Interface 3 rules 1 to 3 and the interface 4 day summary.

use crate::store::points::NewPoint;

use super::gaps::DeletedGaps;
use super::{OVERLAP_GAP_MS, SEGMENT_GAP_MS, haversine_m, rank, round_half_up};

/// Indices of the displayed points of one local day, in order: a point is hidden when a point
/// of a higher-priority source lies within 120 s of it. `points` is in interface 3 rule 2 order.
pub fn displayed(points: &[NewPoint]) -> Vec<usize> {
    let mut by_rank: [Vec<i64>; 5] = Default::default();
    for p in points {
        by_rank[usize::from(rank(p.source))].push(p.ts_ms);
    }
    for times in &mut by_rank {
        times.sort_unstable();
    }
    let near = |times: &[i64], t: i64| {
        let i = times.partition_point(|&x| x < t - OVERLAP_GAP_MS);
        times.get(i).is_some_and(|&x| x <= t + OVERLAP_GAP_MS)
    };
    (0..points.len())
        .filter(|&i| {
            let p = &points[i];
            !by_rank[..usize::from(rank(p.source))]
                .iter()
                .any(|times| near(times, p.ts_ms))
        })
        .collect()
}

/// Splits displayed points (indices into `points`) into route segments: a segment ends before a
/// `break_before` point, at a visit point, at a gap over 600 s, at a position jump (`is_jump`),
/// at a source switch and where a tombstoned key of the source lies between two of its points
/// (`gaps`, DEC-060) or where a purged run breaks the two points' edge (issue #270,
/// `DeletedGaps::purged_within`).
///
/// A visit point (`arrived` or `left`) is a stop marker, never a vertex: it carries iOS's estimate
/// of the place, which can lie hundreds of metres from where the phone was, so joining it to the
/// fixes either side would draw a spike and count distance that was never travelled. It still ends
/// the segment before it, so no line crosses a stay.
pub fn segments(points: &[NewPoint], shown: &[usize], gaps: &DeletedGaps) -> Vec<Vec<usize>> {
    let mut out: Vec<Vec<usize>> = Vec::new();
    let mut current: Vec<usize> = Vec::new();
    for &i in shown {
        let p = &points[i];
        if p.event.is_some() {
            if !current.is_empty() {
                out.push(std::mem::take(&mut current));
            }
            continue;
        }
        if let Some(&last) = current.last() {
            let prev = &points[last];
            if p.break_before
                || p.ts_ms - prev.ts_ms > SEGMENT_GAP_MS
                || p.source != prev.source
                || is_jump(prev, p)
                || gaps.between(p.source, prev.ts_ms, p.ts_ms)
                || gaps.purged_between(prev, p)
            {
                out.push(std::mem::take(&mut current));
            }
        }
        current.push(i);
    }
    if !current.is_empty() {
        out.push(current);
    }
    out
}

/// Whether `b` lies further from `a`, the displayed point before it, than anything Trackex records
/// can travel in the time between them ([`MAX_PLAUSIBLE_SPEED_MPS`]): one of the two is a stray
/// fix, so the edge is neither drawn nor counted. The time counts as at least one second, because
/// two fixes a moment apart differ by their accuracy, not by travel.
fn is_jump(a: &NewPoint, b: &NewPoint) -> bool {
    let seconds = (b.ts_ms - a.ts_ms).max(1000) as f64 / 1000.0;
    haversine_m(a.lat, a.lon, b.lat, b.lon) > MAX_PLAUSIBLE_SPEED_MPS * seconds
}

/// Sum of haversine distances between consecutive points of a segment, metres.
pub fn segment_distance(points: &[NewPoint], seg: &[usize]) -> f64 {
    seg.windows(2)
        .map(|w| {
            let (a, b) = (&points[w[0]], &points[w[1]]);
            haversine_m(a.lat, a.lon, b.lat, b.lon)
        })
        .sum()
}

/// Last minus first timestamp of a segment, milliseconds.
pub fn segment_duration_ms(points: &[NewPoint], seg: &[usize]) -> i64 {
    match (seg.first(), seg.last()) {
        (Some(&a), Some(&b)) => points[b].ts_ms - points[a].ts_ms,
        _ => 0,
    }
}

/// Segment distance over duration, rounded half up to 0.01 m/s; `None` for a zero duration.
pub fn mean_speed(points: &[NewPoint], seg: &[usize]) -> Option<f64> {
    let ms = segment_duration_ms(points, seg);
    (ms > 0).then(|| round_half_up(segment_distance(points, seg) / (ms as f64 / 1000.0), 2))
}

/// Point speeds above this, metres per second, are treated as unknown when computing a day's
/// maximum speed, and an edge that needs a higher one ends its segment (`is_jump`); the phone
/// applies the same number. Stored points are never rewritten.
pub const MAX_PLAUSIBLE_SPEED_MPS: f64 = 340.0;

/// One `GET /v1/days` entry.
#[derive(Clone, Debug, PartialEq)]
pub struct DaySummary {
    pub distance_m: f64,
    pub duration_s: i64,
    pub max_speed_mps: Option<f64>,
    pub point_count: usize,
}

/// The interface 4 summary of one local day's points (interface 3 rule 2 order), with the
/// tombstoned keys between them.
pub fn summary(points: &[NewPoint], gaps: &DeletedGaps) -> DaySummary {
    let shown = displayed(points);
    let segs = segments(points, &shown, gaps);
    let distance: f64 = segs.iter().map(|s| segment_distance(points, s)).sum();
    let duration_ms: i64 = segs.iter().map(|s| segment_duration_ms(points, s)).sum();
    let max_speed = segs
        .iter()
        .flatten()
        .map(|&i| points[i].speed)
        .filter(|s| (0.0..=MAX_PLAUSIBLE_SPEED_MPS).contains(s))
        .fold(None, |m: Option<f64>, s| Some(m.map_or(s, |m| m.max(s))));
    DaySummary {
        distance_m: round_half_up(distance, 1),
        duration_s: duration_ms.div_euclid(1000),
        max_speed_mps: max_speed.map(|s| round_half_up(s, 2)),
        point_count: points.len(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::points::{Event, Source};

    fn pt(t_s: i64, source: Source) -> NewPoint {
        NewPoint {
            device_id: "d".into(),
            ts_ms: t_s * 1000,
            utc_offset_min: 0,
            lat: 50.0,
            lon: 10.0 + t_s as f64 * 1e-4,
            altitude: None,
            horizontal_accuracy: 5.0,
            speed: 1.0,
            course: -1.0,
            source,
            event: None,
            synthetic: false,
            break_before: false,
            keep: false,
            import_run: None,
        }
    }

    #[test]
    fn summary_max_speed_ignores_implausible_speeds_without_touching_points() {
        let mut pts: Vec<NewPoint> = [0, 10, 20, 30]
            .iter()
            .map(|&t| pt(t, Source::Phone))
            .collect();
        pts[1].speed = 7.5;
        pts[2].speed = 4384.29;
        pts[3].speed = 340.01;
        assert_eq!(
            summary(&pts, &DeletedGaps::default()).max_speed_mps,
            Some(7.5)
        );
        assert_eq!(pts[2].speed, 4384.29);
        // The limit itself is still plausible.
        pts[2].speed = MAX_PLAUSIBLE_SPEED_MPS;
        assert_eq!(
            summary(&pts, &DeletedGaps::default()).max_speed_mps,
            Some(340.0)
        );
        // With nothing plausible left the maximum is unknown.
        for p in &mut pts {
            p.speed = 5000.0;
        }
        assert_eq!(summary(&pts, &DeletedGaps::default()).max_speed_mps, None);
    }

    #[test]
    fn history_hides_lower_priority_points_within_120_s() {
        let pts = vec![
            pt(0, Source::Health),
            pt(100, Source::Phone),
            pt(220, Source::Health),
            pt(221, Source::Health),
            pt(400, Source::Overland),
            pt(400, Source::Gpx),
            pt(401, Source::Timeline),
        ];
        // health at 0 and 220 lie within 120 s of the phone point; 221 does not; overland at 400
        // is hidden by gpx; timeline shares the files rank with gpx and stays.
        assert_eq!(displayed(&pts), vec![1, 3, 5, 6]);
    }

    #[test]
    fn history_segments_end_at_breaks_arrivals_gaps_and_source_switches() {
        let mut pts: Vec<NewPoint> = [0, 10, 20, 30, 40, 641, 650, 660, 670]
            .iter()
            .map(|&t| pt(t, Source::Phone))
            .collect();
        pts[2].break_before = true;
        pts[3].event = Some(Event::Arrived);
        pts[8].source = Source::Watch;
        let shown: Vec<usize> = (0..pts.len()).collect();
        assert_eq!(
            segments(&pts, &shown, &DeletedGaps::default()),
            vec![vec![0, 1], vec![2], vec![4], vec![5, 6, 7], vec![8]]
        );
    }

    /// One degree of latitude is about 111,195 m.
    fn north(mut p: NewPoint, metres: f64) -> NewPoint {
        p.lat += metres / 111_195.0;
        p
    }

    #[test]
    fn one_stray_fix_adds_no_line_distance_or_mean_speed() {
        // A walk east, about 71 m per 10 s, whose fourth fix lies 50 km to the north.
        let mut pts: Vec<NewPoint> = [0, 10, 20, 30, 40, 50, 60]
            .iter()
            .map(|&t| pt(t, Source::Gpx))
            .collect();
        pts[3] = north(pts[3].clone(), 50_000.0);
        let shown: Vec<usize> = (0..pts.len()).collect();
        let segs = segments(&pts, &shown, &DeletedGaps::default());
        assert_eq!(segs, vec![vec![0, 1, 2], vec![3], vec![4, 5, 6]]);
        let sum = summary(&pts, &DeletedGaps::default());
        assert!(sum.distance_m < 300.0, "{}", sum.distance_m);
        assert_eq!(sum.duration_s, 40);
        assert_eq!(sum.point_count, 7, "the stray fix stays stored and counted");
        for seg in &segs {
            assert!(mean_speed(&pts, seg).is_none_or(|v| v < 10.0));
        }
    }

    #[test]
    fn an_edge_ends_a_segment_only_above_the_plausible_speed() {
        let joined = |seconds_ms: i64, metres: f64| {
            let a = pt(0, Source::Phone);
            let mut b = north(a.clone(), metres);
            b.ts_ms = seconds_ms;
            segments(&[a, b], &[0, 1], &DeletedGaps::default()).len() == 1
        };
        // An aircraft's 300 m/s stays joined; the limit is 6,800 m in 20 s.
        assert!(joined(20_000, 6_000.0));
        assert!(joined(20_000, 6_790.0));
        assert!(!joined(20_000, 6_810.0));
        // Fixes less than a second apart, or at the same instant, are measured over one second.
        assert!(joined(0, 5.0));
        assert!(joined(100, 330.0));
        assert!(!joined(0, 350.0));
        assert!(!joined(100, 350.0));
    }

    #[test]
    fn visit_points_end_segments_but_are_never_vertices_distance_or_speed() {
        // A walk east (about 71 m per 10 s), an `arrived` estimate 350 m north at 30 s, a stay,
        // a `left` estimate there at 300 s, then the walk on east.
        let mut pts: Vec<NewPoint> = [0, 10, 20, 30, 300, 310, 320]
            .iter()
            .map(|&t| pt(t, Source::Phone))
            .collect();
        for i in [3, 4] {
            pts[i].lat += 350.0 / 111_195.0;
            pts[i].speed = 99.0;
        }
        pts[3].event = Some(Event::Arrived);
        pts[4].event = Some(Event::Left);
        let shown: Vec<usize> = (0..pts.len()).collect();
        let segs = segments(&pts, &shown, &DeletedGaps::default());
        assert_eq!(segs, vec![vec![0, 1, 2], vec![5, 6]]);
        let walked: f64 = segs.iter().map(|s| segment_distance(&pts, s)).sum();
        let sum = summary(&pts, &DeletedGaps::default());
        assert_eq!(sum.distance_m, round_half_up(walked, 1));
        assert!(
            sum.distance_m < 250.0,
            "no spike to the estimate: {}",
            sum.distance_m
        );
        assert_eq!(sum.duration_s, 30);
        assert_eq!(sum.max_speed_mps, Some(1.0));
        assert_eq!(sum.point_count, 7, "visit points stay stored and counted");
    }

    #[test]
    fn history_segments_end_where_a_tombstoned_key_of_the_source_lies_between() {
        let pts: Vec<NewPoint> = [0, 10, 20, 30, 40]
            .iter()
            .map(|&t| pt(t, Source::Gpx))
            .collect();
        let shown: Vec<usize> = (0..pts.len()).collect();
        // A gpx key at 25 s splits 20..30; a phone key at 5 s and a gpx key at 40 s (not strictly
        // between) split nothing.
        let gaps = DeletedGaps::from_keys(vec![
            (Source::Phone, vec![5_000]),
            (Source::Gpx, vec![25_000, 40_000]),
        ]);
        assert_eq!(
            segments(&pts, &shown, &gaps),
            vec![vec![0, 1, 2], vec![3, 4]]
        );
    }
}
