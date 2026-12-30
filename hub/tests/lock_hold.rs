//! The store lock during history reads: a cold tracks build (issue #125) and the first visit index
//! after a restart (issue #110) ran wholly under it, so an upload from the phone waited for the
//! whole read. So did the drawing of a cold route tile. A second request is now served while they
//! run: a one-point ingest every few milliseconds during the read must never wait for most of it.
//! An area deletion, which has to look at every stored point, lets uploads through in the same way.

#[path = "support/overlap.rs"]
mod overlap;
#[path = "support/synth.rs"]
mod synth;

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use synth::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

/// A database file with 450,000 synthetic points on 150 days, written once for all the tests here:
/// writing it takes far longer than any of them.
fn large_history() -> &'static [u8] {
    static BYTES: OnceLock<Vec<u8>> = OnceLock::new();
    BYTES.get_or_init(|| {
        let file = std::env::temp_dir().join(format!(
            "trackex-large-history-{}.sqlite",
            std::process::id()
        ));
        let _ = std::fs::remove_file(&file);
        drop(hub::store::Store::open(&file).unwrap());
        let mut db = rusqlite::Connection::open(&file).unwrap();
        assert_eq!(write_synthetic_history(&mut db, 150, 3_000), 450_000);
        // The file alone holds everything once the last connection has checkpointed the log.
        db.close().unwrap();
        let bytes = std::fs::read(&file).unwrap();
        std::fs::remove_file(&file).unwrap();
        bytes
    })
}

/// Runs `path` and, until it answers, one-point ingests one after another: the read's time and
/// reply with the longest any ingest waited. At least one ingest must run inside the read.
///
/// Every ingest sends the same, already stored point: it takes the writer's path without moving
/// the data revision, which would leave a tracks read without a validator.
async fn read_with_ingests(hub: Arc<Hub>, path: &str) -> (Duration, Reply, Duration) {
    // 2019-06-01T10:00:00Z: before every day the reads look at.
    let batch = [feature(
        &phone_point(1_559_383_200_000, 47.0, 19.0),
        "probe",
    )];
    hub.ingest(&batch).await;
    let stored = data_revision(&hub);
    hub.ingest(&batch).await;
    assert_eq!(data_revision(&hub), stored, "the probe changes the history");

    let done = Arc::new(AtomicBool::new(false));
    let probe = {
        let (hub, done) = (Arc::clone(&hub), Arc::clone(&done));
        tokio::spawn(async move {
            let mut ingests = Vec::new();
            while !done.load(Ordering::SeqCst) {
                let started = Instant::now();
                hub.ingest(&batch).await;
                ingests.push((started, Instant::now()));
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            ingests
        })
    };
    // The probe starts first, so the read never waits for it.
    tokio::time::sleep(Duration::from_millis(20)).await;
    let started = Instant::now();
    let reply = read(&hub, path).await;
    let finished = Instant::now();
    done.store(true, Ordering::SeqCst);
    let ingests = probe.await.unwrap();
    let elapsed = finished - started;
    let during = overlap::within(&ingests, (started, finished));
    let worst = overlap::longest(&ingests);
    println!("{path}: read {elapsed:?}, {during} ingests inside it, longest ingest {worst:?}");
    assert!(during > 0, "no ingest ran during the {elapsed:?} read");
    (elapsed, reply, worst)
}

fn data_revision(hub: &Hub) -> i64 {
    hub.db()
        .query_row("SELECT data_revision FROM tile_summary_state", [], |r| {
            r.get(0)
        })
        .unwrap()
}

/// `GET path`; a tile's binary body comes back as an empty text.
async fn read(hub: &Hub, path: &str) -> Reply {
    if path.starts_with("/v1/tiles/") {
        get_tile(hub, path).await
    } else {
        hub.get(path).await
    }
}

async fn get_tile(hub: &Hub, path: &str) -> Reply {
    let mut stream = TcpStream::connect(hub.addr).await.unwrap();
    let head = format!(
        "GET {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Authorization: Bearer {}\r\n\r\n",
        hub.bearer
    );
    stream.write_all(head.as_bytes()).await.unwrap();
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.unwrap();
    let end = raw.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
    let head = std::str::from_utf8(&raw[..end]).unwrap();
    Reply {
        status: head[9..12].parse().unwrap(),
        etag: head.lines().find_map(|l| {
            let (k, v) = l.split_once(':')?;
            k.eq_ignore_ascii_case("etag").then(|| v.trim().to_owned())
        }),
        body: String::new(),
    }
}

/// Every upload while recording drops the tiles round it, so looking at the map builds them again;
/// each was drawn under the store lock. It is drawn on a read connection now.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_cold_tile_lets_ingest_through() {
    let hub = Arc::new(Hub::start_from("lock-tile", false, Some(large_history())).await);
    hub.warm();
    let (nx, ny) = hub::geo::tiles::normalised(47.4979, 19.0402).unwrap();
    let path = format!(
        "/v1/tiles/13/{}/{}",
        (nx * 8_192.0) as u32,
        (ny * 8_192.0) as u32
    );
    let (elapsed, reply, worst) = read_with_ingests(Arc::clone(&hub), &path).await;
    assert_eq!(reply.status, 200);
    assert!(reply.etag.is_some(), "every day is warm: final");
    assert!(
        worst < elapsed / 2,
        "an ingest waited {worst:?} of a {elapsed:?} tile"
    );
    // It was kept, although it was not drawn under the lock.
    let kept: i64 = hub
        .db()
        .query_row("SELECT count(*) FROM tiles", [], |r| r.get(0))
        .unwrap();
    assert_eq!(kept, 1);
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

/// After a start the visit index is empty, and the first map waited for the whole history to be
/// read. With the background at work it answers at once without a validator, and the counts are
/// right as soon as the background has read every day.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_first_tracks_read_leaves_the_visit_index_to_the_background() {
    let hub = Hub::start_from("lock-visits-background", true, Some(large_history())).await;
    hub::geo::day::rebuild_day(&hub.db(), "2020-01-01").unwrap();
    let path = "/v1/tracks?period=day&at=2020-01-01&level=3";
    let first = hub.get(path).await;
    assert_eq!(first.json::<Tracks>().features.len(), 1);
    assert_eq!(first.etag, None, "the counts are not known yet");

    let deadline = Instant::now() + Duration::from_secs(120);
    let last = loop {
        let reply = hub.get(path).await;
        if reply.etag.is_some() {
            break reply.json::<Tracks>();
        }
        assert!(Instant::now() < deadline, "the index was never finished");
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    let index = hub::geo::visits::VisitCache::default()
        .index(&hub.db())
        .unwrap();
    let lines = &last.features[0];
    let mut most = 0;
    for (line, props) in lines
        .geometry
        .coordinates
        .iter()
        .zip(&lines.properties.lines)
    {
        let (a, b) = (line[0], line[line.len() - 1]);
        let want = index.visits((a[1], a[0]), (b[1], b[0]));
        assert_eq!(props.visits, want);
        most = most.max(want);
    }
    assert!(most > 0);
}

/// Round 2 review: a warm one-day page after a restart still read every changed day's raw points
/// for `visits` under the store lock, so one large import elsewhere (here 300,000 points on
/// another day) held up phone uploads for that whole read. The index is now read on a WAL read
/// connection outside the writer's lock.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_warm_day_page_reads_the_visit_index_outside_the_store_lock() {
    let hub = Arc::new(Hub::start("lock-reader").await);
    {
        let mut db = hub.db();
        let tx = db.transaction().unwrap();
        let mut stmt = tx
            .prepare(
                "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon, altitude,
                 horizontal_accuracy, speed, course, source, event, synthetic, break_before, keep)
                 VALUES ('import', ?1, 0, ?2, ?3, ?4, NULL, 5.0, 1.0, -1.0, 'gpx',
                 NULL, 0, 0, 0)",
            )
            .unwrap();
        // 2026-04-01 from 00:00 UTC: 300,000 imported fixes 0.25 s apart.
        let import = 1_775_001_600_000_i64;
        for i in 0..300_000_i64 {
            let (lat, lon) = unproject(47.5, 19.0, (i % 1000) as f64, (i / 1000) as f64);
            stmt.execute(rusqlite::params![import + i * 250, "2026-04-01", lat, lon])
                .unwrap();
        }
        // 2026-04-02 at noon: a short walk.
        let walk = 1_775_131_200_000_i64;
        for i in 0..20_i64 {
            let (lat, lon) = unproject(47.5, 19.0, i as f64 * 15.0, 0.0);
            stmt.execute(rusqlite::params![walk + i * 10_000, "2026-04-02", lat, lon])
                .unwrap();
        }
        drop(stmt);
        tx.commit().unwrap();
    }
    hub::geo::day::rebuild_day(&hub.db(), "2026-04-02").unwrap();
    let (elapsed, reply, worst) = read_with_ingests(
        Arc::clone(&hub),
        "/v1/tracks?period=day&at=2026-04-02&level=3",
    )
    .await;
    let page: Tracks = reply.json();
    assert_eq!(page.features.len(), 1);
    assert!(
        worst < elapsed / 2,
        "an ingest waited {worst:?} of a {elapsed:?} warm one-day read"
    );
}

/// H1 (review 1209): `GET /v1/days` summed every point of each stale day on its page (up to 366
/// days) under the store lock, so after an import one days read stalled uploads and every bearer
/// check. The stale summaries are now summed on the read connection and written back briefly.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_cold_days_page_lets_ingest_through() {
    let hub = Arc::new(Hub::start_from("lock-days", false, Some(large_history())).await);
    let (elapsed, reply, worst) =
        read_with_ingests(Arc::clone(&hub), "/v1/days?from=2020-01-01&to=2020-12-31").await;
    let page: serde_json::Value = reply.json();
    assert_eq!(page["days"].as_array().unwrap().len(), 150);
    assert!(
        worst < elapsed / 2,
        "an ingest waited {worst:?} of a {elapsed:?} cold days page"
    );
    // The summaries were stored: a second read sums nothing and agrees.
    let again: serde_json::Value = hub
        .get("/v1/days?from=2020-01-01&to=2020-12-31")
        .await
        .json();
    assert_eq!(again["days"], page["days"]);
    let stored: i64 = hub
        .db()
        .query_row("SELECT COUNT(*) FROM day_summary", [], |r| r.get(0))
        .unwrap();
    assert!(stored >= 150, "{stored} summaries stored");
}

async fn delete_area(hub: &Hub, c: &Circle) -> String {
    let body = format!(
        r#"{{"lat":{},"lon":{},"radius_m":{}}}"#,
        c.lat, c.lon, c.radius_m
    );
    let mut stream = TcpStream::connect(hub.addr).await.unwrap();
    let head = format!(
        "POST /v1/points/delete-area HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Content-Length: {}\r\nAuthorization: Bearer {}\r\n\r\n{body}",
        body.len(),
        hub.bearer
    );
    stream.write_all(head.as_bytes()).await.unwrap();
    let mut raw = String::new();
    stream.read_to_string(&mut raw).await.unwrap();
    raw
}

/// The circle is small, but finding what lies in it means reading all 450,000 points, and nearly
/// every day passes near it. That read, and the rebuild of the changed days, held the store lock.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_area_deletion_lets_uploads_through() {
    let hub = Arc::new(Hub::start_from("waits-area", false, Some(large_history())).await);
    let (lat, lon): (f64, f64) = hub
        .db()
        .query_row("SELECT lat, lon FROM points WHERE id = 200000", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .unwrap();
    // A phone recording far away: each upload follows the last one, years after the history.
    let probe_point = |n: i64| feature(&phone_point(T0 + n * 1_000, 47.0, 19.0), "probe");
    hub.ingest(&[probe_point(0)]).await;
    let done = Arc::new(AtomicBool::new(false));
    let probe = tokio::spawn({
        let (hub, done) = (Arc::clone(&hub), Arc::clone(&done));
        async move {
            let mut uploads = Vec::new();
            let mut n = 1;
            while !done.load(Ordering::SeqCst) {
                let started = Instant::now();
                hub.ingest(&[probe_point(n)]).await;
                uploads.push((started, Instant::now()));
                n += 1;
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            uploads
        }
    });
    tokio::time::sleep(Duration::from_millis(20)).await;
    let circle = Circle {
        lat,
        lon,
        radius_m: 20.0,
    };
    let started = Instant::now();
    let reply = delete_area(&hub, &circle).await;
    let finished = Instant::now();
    done.store(true, Ordering::SeqCst);
    let uploads = probe.await.unwrap();
    let elapsed = finished - started;
    let during = overlap::within(&uploads, (started, finished));
    let worst = overlap::longest(&uploads);
    println!("area deletion {elapsed:?}, {during} uploads inside it, longest upload {worst:?}");
    assert!(reply.starts_with("HTTP/1.1 200"), "{reply}");
    assert!(!reply.ends_with(r#"{"deleted":0}"#), "{reply}");
    assert!(
        during > 0,
        "no upload completed during the {elapsed:?} area deletion"
    );
    assert!(
        worst < elapsed / 2,
        "an upload waited {worst:?} of a {elapsed:?} area deletion"
    );
    // Every upload that was acknowledged meanwhile is stored.
    let stored: i64 = hub
        .db()
        .query_row(
            "SELECT count(*) FROM points WHERE device_id = 'probe'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    // The one before the deletion and every one from the worker.
    assert_eq!(stored, 1 + i64::try_from(uploads.len()).unwrap());
}
