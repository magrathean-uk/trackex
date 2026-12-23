//! Writers that meet each other: an upload waits for another process that is writing, and an area
//! deletion, which has to look at every stored point, lets uploads and sign-in through meanwhile.

#[path = "support/synth.rs"]
mod synth;

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use synth::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

/// A command such as `trackex-hub invite` writes on a connection of its own. An upload that meets
/// it waits for it; it is not refused with 500, which a transaction that starts with a read would
/// be the moment it asks to write.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_upload_waits_for_another_writer() {
    let hub = Arc::new(Hub::start("waits-writer").await);
    let other = hub.db();
    other
        .execute_batch("BEGIN IMMEDIATE; UPDATE devices SET name = 'renamed'")
        .unwrap();
    let started = Instant::now();
    let upload = tokio::spawn({
        let hub = Arc::clone(&hub);
        // Panics on any answer but 200.
        async move {
            hub.ingest(&[feature(&phone_point(T0, 47.0, 19.0), "probe")])
                .await;
        }
    });
    tokio::time::sleep(Duration::from_millis(700)).await;
    other.execute_batch("COMMIT").unwrap();
    upload.await.expect("the upload was refused");
    assert!(started.elapsed() >= Duration::from_millis(700));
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
    let hub = Arc::new(Hub::start("waits-area").await);
    assert_eq!(write_synthetic_history(&mut hub.db(), 150, 3_000), 450_000);
    let (lat, lon): (f64, f64) = hub
        .db()
        .query_row("SELECT lat, lon FROM points WHERE id = 200000", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .unwrap();
    // The big insert above is out of the way before anything is timed.
    hub.db()
        .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |_| Ok(()))
        .unwrap();
    // A phone recording far away: each upload follows the last one, years after the history.
    let probe_point = |n: i64| feature(&phone_point(T0 + n * 1_000, 47.0, 19.0), "probe");
    hub.ingest(&[probe_point(0)]).await;
    let done = Arc::new(AtomicBool::new(false));
    let probe = tokio::spawn({
        let (hub, done) = (Arc::clone(&hub), Arc::clone(&done));
        async move {
            let mut worst = Duration::ZERO;
            let mut n = 1;
            while !done.load(Ordering::SeqCst) {
                let started = Instant::now();
                hub.ingest(&[probe_point(n)]).await;
                worst = worst.max(started.elapsed());
                n += 1;
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
            (worst, n)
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
    let elapsed = started.elapsed();
    done.store(true, Ordering::SeqCst);
    let (worst, uploads) = probe.await.unwrap();
    println!("area deletion {elapsed:?}, {uploads} uploads, longest upload {worst:?}");
    assert!(reply.starts_with("HTTP/1.1 200"), "{reply}");
    assert!(!reply.ends_with(r#"{"deleted":0}"#), "{reply}");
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
    assert_eq!(stored, uploads);
}
