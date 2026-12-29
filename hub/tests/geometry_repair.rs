//! Issue #137: a tile read that finds a day without its line box row, past the work budget, leads
//! the running warmer to repair it, and the tile becomes final. Synthetic coordinates only.

#[path = "support/synth.rs"]
mod synth;

use std::time::Duration;

use hub::geo::day::{Line, feature_text_boxed, rebuild_day};
use hub::geo::tiles::normalised;
use hub::store::geometry;
use synth::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

/// High latitude, so that tiles are narrow and a long edge visits many of them.
const LAT: f64 = 84.0;
const LON: f64 = 10.21;
const OLDER: &str = "2026-06-12";
const NEWER: &str = "2026-06-13";

/// Whether the tile reply is final (tagged and cacheable).
async fn is_final(hub: &Hub, path: &str) -> bool {
    let mut stream = TcpStream::connect(hub.addr).await.unwrap();
    let head = format!(
        "GET {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Authorization: Bearer {}\r\n\r\n",
        hub.bearer
    );
    stream.write_all(head.as_bytes()).await.unwrap();
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.unwrap();
    let split = raw.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
    let head = String::from_utf8(raw[..split].to_vec())
        .unwrap()
        .to_ascii_lowercase();
    assert!(head.starts_with("http/1.1 200"), "{head}");
    let tagged = head.contains("\r\netag:");
    assert_eq!(tagged, !head.contains("no-store"), "{head}");
    tagged
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn tiles_a_box_row_missing_past_the_work_budget_is_repaired() {
    let hub = Hub::start_with("geometry-repair", true).await;
    let mut db = hub.db();
    db.busy_timeout(Duration::from_secs(5)).unwrap();
    for noon in [1_781_265_600_000_i64, 1_781_352_000_000] {
        let points: Vec<Point> = (0..5)
            .map(|i| phone_point(noon + i * 20_000, LAT, LON + i as f64 * 0.0005))
            .collect();
        insert_direct(&mut db, &points, "synthetic");
    }
    rebuild_day(&db, OLDER).unwrap();
    rebuild_day(&db, NEWER).unwrap();

    // The newer day, drawn first, alone uses up the tile's work budget: 250 000 edges of under
    // 5 km, each walking dozens of the narrow tiles.
    let line = Line {
        source: "phone".into(),
        mean_speed_mps: None,
        coordinates: (0..250_000)
            .map(|i| [if i % 2 == 0 { 10.0 } else { 10.42 }, LAT])
            .collect(),
    };
    let (text, boxes) = feature_text_boxed(NEWER, &[line]);
    geometry::put(&db, NEWER, 0, &text, 250_000).unwrap();
    geometry::put_boxes(&db, NEWER, 0, &boxes).unwrap();
    assert_eq!(
        db.execute(
            "DELETE FROM day_line_boxes WHERE day = ?1 AND level = 0",
            [OLDER]
        )
        .unwrap(),
        1
    );

    let (nx, ny) = normalised(LAT, LON).unwrap();
    let path = format!(
        "/v1/tiles/16/{}/{}",
        (nx * 65_536.0) as u32,
        (ny * 65_536.0) as u32
    );
    // Partial: the budget ran out before the older day, whose missing row makes it cold.
    assert!(!is_final(&hub, &path).await);
    tokio::time::timeout(Duration::from_secs(60), async {
        while !geometry::is_warm(&db, OLDER, 0).unwrap() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("the box row was never rebuilt");
    for version in [1, 2] {
        assert!(
            is_final(&hub, &format!("{path}?v={version}")).await,
            "v{version}"
        );
    }
}
