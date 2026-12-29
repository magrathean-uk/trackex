//! Issue #138: two builds of one day finish one after the other while its tile is being served.
//! Synthetic coordinates only.

#[path = "support/synth.rs"]
mod synth;

use hub::geo::day::{build_levels, read_day, write_built};
use hub::geo::tiles::normalised;
use synth::*;

const DAY: &str = "2026-06-14";

fn scalar(db: &rusqlite::Connection, sql: &str) -> i64 {
    db.query_row(sql, [], |r| r.get(0)).unwrap()
}

#[tokio::test]
async fn tiles_a_late_duplicate_build_leaves_the_served_tile_stored() {
    let hub = Hub::start("geometry-reuse").await;
    let mut db = hub.db();
    let points: Vec<Point> = (0..5)
        .map(|i| phone_point(T0 + i * 20_000, 50.0, 10.0 + i as f64 * 0.001))
        .collect();
    insert_direct(&mut db, &points, "synthetic");
    let early = build_levels(read_day(&db, DAY).unwrap());
    let late = build_levels(read_day(&db, DAY).unwrap());
    assert!(write_built(&db, &early).unwrap());

    let (nx, ny) = normalised(50.0, 10.002).unwrap();
    let path = format!(
        "/v1/tiles/12/{}/{}",
        (nx * 4_096.0) as u32,
        (ny * 4_096.0) as u32
    );
    // The payload is binary: only the stored row is read back, not the reply.
    let mut stream = tokio::net::TcpStream::connect(hub.addr).await.unwrap();
    let head = format!(
        "GET {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Authorization: Bearer {}\r\n\r\n",
        hub.bearer
    );
    tokio::io::AsyncWriteExt::write_all(&mut stream, head.as_bytes())
        .await
        .unwrap();
    let mut reply = Vec::new();
    tokio::io::AsyncReadExt::read_to_end(&mut stream, &mut reply)
        .await
        .unwrap();
    assert!(reply.starts_with(b"HTTP/1.1 200"));

    let tiles = "SELECT count(*) FROM tiles";
    let revision = "SELECT geometry_revision FROM tile_summary_state";
    assert_eq!(scalar(&db, tiles), 1, "the final tile is stored");
    let before = scalar(&db, revision);
    assert!(write_built(&db, &late).unwrap());
    assert_eq!(scalar(&db, tiles), 1);
    assert_eq!(scalar(&db, revision), before);
}
