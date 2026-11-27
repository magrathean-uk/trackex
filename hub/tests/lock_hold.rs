//! The store lock during history reads: a cold tracks build (issue #125) and the first visit index
//! after a restart (issue #110) ran wholly under it, so an upload from the phone waited for the
//! whole read. A second request is now served while they run: a one-point ingest every few
//! milliseconds during the read must never wait for most of it.

#[path = "support/synth.rs"]
mod synth;

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use synth::*;

/// Runs `path` and, until it answers, one-point ingests one after another: the read's time and
/// reply with the longest any ingest waited.
async fn read_with_ingests(hub: Arc<Hub>, path: &str) -> (Duration, Reply, Duration) {
    let done = Arc::new(AtomicBool::new(false));
    let probe = {
        let (hub, done) = (Arc::clone(&hub), Arc::clone(&done));
        tokio::spawn(async move {
            // 2019-06-01T10:00:00Z: before every day the reads look at.
            let mut ts = 1_559_383_200_000_i64;
            let mut worst = Duration::ZERO;
            let mut probes = 0;
            while !done.load(Ordering::SeqCst) {
                let started = Instant::now();
                hub.ingest(&[feature(&phone_point(ts, 47.0, 19.0), "probe")])
                    .await;
                worst = worst.max(started.elapsed());
                probes += 1;
                ts += 1_000;
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            (worst, probes)
        })
    };
    // The probe starts first, so the read never waits for it.
    tokio::time::sleep(Duration::from_millis(20)).await;
    let started = Instant::now();
    let reply = hub.get(path).await;
    let elapsed = started.elapsed();
    done.store(true, Ordering::SeqCst);
    let (worst, probes) = probe.await.unwrap();
    println!("{path}: read {elapsed:?}, {probes} ingests, longest ingest {worst:?}");
    (elapsed, reply, worst)
}

/// Issue #125: a dense cold day within the request's point budget was simplified and serialised
/// under the store lock. Now it is read under it, built outside it and written back.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_cold_tracks_build_lets_ingest_through() {
    let hub = Arc::new(Hub::start("lock-cold").await);
    // 2026-03-01 from 05:00 UTC: 100,000 fixes 0.4 s apart along a 3 m zigzag, so level 0 keeps
    // every one and each simplification stretch does its most work.
    let start = 1_772_341_200_000_i64;
    {
        let mut db = hub.db();
        let tx = db.transaction().unwrap();
        let mut stmt = tx
            .prepare(
                "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon, altitude,
                 horizontal_accuracy, speed, course, source, event, synthetic, break_before, keep)
                 VALUES ('dense', ?1, 0, '2026-03-01', ?2, ?3, NULL, 5.0, 1.0, -1.0, 'phone',
                 NULL, 0, 0, 0)",
            )
            .unwrap();
        for i in 0..100_000_i64 {
            let side = if i % 2 == 0 { 3.0 } else { -3.0 };
            let (lat, lon) = unproject(47.5, 19.0, i as f64 * 0.4, side);
            stmt.execute(rusqlite::params![start + i * 400, lat, lon])
                .unwrap();
        }
        drop(stmt);
        tx.commit().unwrap();
    }
    let (elapsed, reply, worst) = read_with_ingests(
        Arc::clone(&hub),
        "/v1/tracks?period=day&at=2026-03-01&level=0",
    )
    .await;
    let page: Tracks = reply.json();
    assert!(reply.etag.is_some(), "the cold day fits the budget: final");
    assert_eq!(page.features.len(), 1);
    assert!(page.vertices() > 50_000);
    assert!(
        worst < elapsed / 2,
        "an ingest waited {worst:?} of a {elapsed:?} cold build"
    );
}

/// Issue #110: the first tracks page after a restart indexed every day's points for `visits`
/// under the store lock, though the page's own geometry was warm. Now each changed day is read
/// in its own hold of the lock.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_first_visit_index_lets_ingest_through() {
    let hub = Arc::new(Hub::start("lock-visits").await);
    let written = write_synthetic_history(&mut hub.db(), 150, 3_000);
    assert_eq!(written, 450_000);
    // Only the page's own day is warm: 2020-01-01.
    hub::geo::day::rebuild_day(&hub.db(), "2020-01-01").unwrap();
    let (elapsed, reply, worst) = read_with_ingests(
        Arc::clone(&hub),
        "/v1/tracks?period=day&at=2020-01-01&level=3",
    )
    .await;
    let page: Tracks = reply.json();
    assert_eq!(page.features.len(), 1);
    // Every line starts and ends near home on this day; other days pass there too.
    let visits: Vec<u32> = page.features[0]
        .properties
        .lines
        .iter()
        .map(|l| l.visits)
        .collect();
    assert!(!visits.is_empty());
    assert!(
        worst < elapsed / 2,
        "an ingest waited {worst:?} of a {elapsed:?} first read"
    );
}
