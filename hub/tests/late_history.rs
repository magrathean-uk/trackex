//! A purged interval between two installs' fixes of one instant: day detail, the day summary and
//! the track lines agree, within a page and across the 5,000-point page boundary.

#[path = "support/synth.rs"]
mod synth;

use hub::store::points::{NewPoint, Source, insert_point};
use synth::*;

const DAY: &str = "2026-06-14";
const PAGE: i64 = 5_000;

fn point(device: &str, ts_ms: i64, lon: f64) -> NewPoint {
    NewPoint {
        device_id: device.into(),
        ts_ms,
        utc_offset_min: 60,
        lat: 50.0,
        lon,
        altitude: None,
        horizontal_accuracy: 5.0,
        speed: 5.0,
        course: -1.0,
        source: Source::Phone,
        event: None,
        synthetic: false,
        break_before: false,
        keep: false,
        import_run: None,
    }
}

/// `before` fixes of install `a`, then a fix of `a` and one of `b` at the same instant, then one
/// more of `b`; the instant alone is a purged run of `a`.
async fn check(tag: &str, before: i64) {
    let hub = Hub::start(tag).await;
    let tie = T0 + before * 100;
    {
        let db = hub.db();
        let tx = db.unchecked_transaction().unwrap();
        for i in 0..before {
            let p = point("a", T0 + i * 100, 10.0 + i as f64 * 1e-5);
            insert_point(&tx, &p).unwrap();
        }
        let lon = 10.0 + before as f64 * 1e-5;
        for p in [
            point("a", tie, lon),
            point("b", tie, lon + 1e-4),
            point("b", tie + 10_000, lon + 2e-4),
        ] {
            insert_point(&tx, &p).unwrap();
        }
        tx.execute(
            "INSERT INTO purged_run (device_id, from_ms, to_ms) VALUES ('a', ?1, ?1)",
            [tie],
        )
        .unwrap();
        tx.commit().unwrap();
    }

    let mut points = Vec::new();
    let mut path = format!("/v1/days/{DAY}");
    loop {
        let page: Detail = hub.get(&path).await.json();
        points.extend(page.points);
        match page.cursor {
            Some(cursor) => path = format!("/v1/days/{DAY}?cursor={cursor}"),
            None => break,
        }
    }
    let count = usize::try_from(before).unwrap() + 3;
    assert_eq!(points.len(), count, "{tag}");
    let broken: Vec<usize> = (0..count).filter(|&i| points[i].break_before).collect();
    // The run's own instant, the tied fix of the other install and the edge leaving the run.
    assert_eq!(broken, [count - 3, count - 2, count - 1], "{tag}");

    // What a client that joins the detail points would count is what the summary counts.
    let (mut distance, mut duration_ms) = (0.0, 0);
    for pair in points.windows(2) {
        if !pair[1].break_before {
            distance += hub::geo::haversine_m(pair[0].lat, pair[0].lon, pair[1].lat, pair[1].lon);
            duration_ms += ts_ms(&pair[1]) - ts_ms(&pair[0]);
        }
    }
    let days: Days = hub
        .get(&format!("/v1/days?from={DAY}&to={DAY}"))
        .await
        .json();
    assert!((days.days[0].distance_m - distance).abs() <= 0.1, "{tag}");
    assert_eq!(days.days[0].duration_s, duration_ms / 1000, "{tag}");

    // One line, up to the last fix before the run; nothing is drawn from the run onwards.
    let tracks: Tracks = hub
        .get(&format!("/v1/tracks?period=day&at={DAY}&level=0"))
        .await
        .json();
    let lines = &tracks.features[0].geometry.coordinates;
    assert_eq!(lines.len(), 1, "{tag}: {lines:?}");
    let end = lines[0].last().unwrap()[0];
    assert!((end - points[count - 4].lon).abs() < 5e-6, "{tag}: {end}");
}

#[tokio::test(flavor = "multi_thread")]
async fn history_a_purged_instant_breaks_tied_fixes_within_a_page() {
    check("tie-page", 3).await;
}

/// The fix of `a` at the instant is the last of the first page, the tied one opens the second.
#[tokio::test(flavor = "multi_thread")]
async fn history_a_purged_instant_breaks_tied_fixes_across_the_page_boundary() {
    check("tie-boundary", PAGE - 1).await;
}
