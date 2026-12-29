//! v1.1 route tiles: `GET /v1/tiles/{z}/{x}/{y}` behind the bearer, a cheap strong ETag, tiles
//! built only from the cached day geometry, and every ingest, deletion or tombstone dropping the
//! tiles the day touched. Synthetic coordinates only.

#[path = "support/synth.rs"]
mod synth;

use hub::geo::format_utc_ms;
use hub::geo::tiles::{
    CLIP_MARGIN, NO_SPEED, SegmentKey, decode, decode_v2, empty_payload, empty_payload_version,
    level_for_zoom, normalised, speed_bin, tile_pixel,
};
use synth::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

const DEVICE: &str = "0E3B6F8A-1C2D-4E5F-8A9B-0C1D2E3F4A5B";
const RUN: &str = "7B1D2C3E-4F50-4A61-9B72-8C93A4B5C6D7";
const DAY: &str = "2026-06-14";
const LAT: f64 = 47.5;
const LON: f64 = 19.0;

struct Raw {
    status: u16,
    etag: Option<String>,
    cache_control: Option<String>,
    body: Vec<u8>,
}

/// One request with a binary reply.
async fn send(hub: &Hub, method: &str, path: &str, bearer: bool, extra: &[(&str, &str)]) -> Raw {
    send_body(hub, method, path, bearer, extra, "").await
}

async fn send_body(
    hub: &Hub,
    method: &str,
    path: &str,
    bearer: bool,
    extra: &[(&str, &str)],
    body: &str,
) -> Raw {
    let mut stream = TcpStream::connect(hub.addr).await.unwrap();
    let mut head = format!(
        "{method} {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Content-Length: {}\r\nContent-Type: application/json\r\n",
        body.len()
    );
    if bearer {
        head.push_str(&format!("Authorization: Bearer {}\r\n", hub.bearer));
    }
    for (k, v) in extra {
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    head.push_str("\r\n");
    stream.write_all(head.as_bytes()).await.unwrap();
    stream.write_all(body.as_bytes()).await.unwrap();
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.unwrap();
    let split = raw.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
    let head = String::from_utf8(raw[..split].to_vec()).unwrap();
    let status = head[9..12].parse().unwrap();
    let header = |name: &str| {
        head.lines().find_map(|l| {
            let (k, v) = l.split_once(':')?;
            k.eq_ignore_ascii_case(name).then(|| v.trim().to_owned())
        })
    };
    Raw {
        status,
        etag: header("etag"),
        cache_control: header("cache-control"),
        body: raw[split + 4..].to_vec(),
    }
}

/// Tile `z/x/y` once every day's geometry is warm (as the background warmer leaves it): a final
/// reply with a tag.
async fn tile(hub: &Hub, z: u8, x: u32, y: u32) -> Raw {
    hub.warm();
    let r = tile_cold(hub, z, x, y).await;
    assert!(r.etag.is_some() && r.cache_control.is_none(), "{z}/{x}/{y}");
    r
}

/// Tile `z/x/y` as the store stands, cold days included.
async fn tile_cold(hub: &Hub, z: u8, x: u32, y: u32) -> Raw {
    let r = send(hub, "GET", &format!("/v1/tiles/{z}/{x}/{y}"), true, &[]).await;
    assert_eq!(r.status, 200, "{}", String::from_utf8_lossy(&r.body));
    if r.body.len() > empty_payload().len() {
        assert_eq!(payload_key(&r.body), (u32::from(z), x, y));
    }
    r
}

/// The `(z, x, y)` a payload with segments says it is, in either version.
fn payload_key(body: &[u8]) -> (u32, u32, u32) {
    let at = |i: usize| u32::from_le_bytes(body[i..i + 4].try_into().unwrap());
    assert_eq!(at(4), 1, "a payload without a tile has no key");
    (at(8), at(12), at(16))
}

/// The segments of a horizontal line in pixel row `row`, as the merged stretches of x they cover.
fn stretches(segments: &[SegmentKey], row: i32) -> Vec<(i32, i32)> {
    let mut spans: Vec<(i32, i32)> = segments
        .iter()
        .map(|s| {
            assert_eq!((i32::from(s.y1), i32::from(s.y2)), (row, row), "{s:?}");
            let (a, b) = (i32::from(s.x1), i32::from(s.x2));
            (a.min(b), a.max(b))
        })
        .collect();
    spans.sort_unstable();
    let mut merged: Vec<(i32, i32)> = Vec::new();
    for span in spans {
        match merged.last_mut() {
            Some(last) if span.0 <= last.1 => last.1 = last.1.max(span.1),
            _ => merged.push(span),
        }
    }
    merged
}

/// The tile holding `(lat, lon)` at `z`.
fn tile_of(lat: f64, lon: f64, z: u8) -> (u32, u32) {
    let (nx, ny) = normalised(lat, lon).unwrap();
    let n = f64::from(1u32 << z);
    ((nx * n) as u32, (ny * n) as u32)
}

/// `n` points of `source` every 20 s from 08:00 UTC on `DAY`, about 70 m apart going east from
/// `(lat, lon)`.
fn track(source: &str, lat: f64, lon: f64, n: i64) -> Vec<Point> {
    let start = T0 - 3 * 3_600_000;
    (0..n)
        .map(|i| {
            let mut p = phone_point(start + i * 20_000, lat, lon + i as f64 * 0.001);
            p.source = source.into();
            p
        })
        .collect()
}

fn features(points: &[Point], run: Option<&str>) -> Vec<String> {
    points
        .iter()
        .map(|p| {
            let f = feature(p, DEVICE);
            match run {
                Some(run) => f.replacen(
                    "\"properties\":{",
                    &format!("\"properties\":{{\"trackex_import_run\":\"{run}\","),
                    1,
                ),
                None => f,
            }
        })
        .collect()
}

fn count(hub: &Hub, sql: &str) -> i64 {
    hub.db().query_row(sql, [], |r| r.get(0)).unwrap()
}

/// Every vertex of the day's geometry at `level`, as served by `GET /v1/tracks`.
async fn day_vertices(hub: &Hub, level: u8) -> Vec<[f64; 2]> {
    let t: Tracks = hub
        .get(&format!("/v1/tracks?period=day&at={DAY}&level={level}"))
        .await
        .json();
    t.features
        .iter()
        .flat_map(|f| f.geometry.coordinates.iter().flatten().copied())
        .collect()
}

/// Every endpoint of every segment of the tile is a vertex of the day geometry at the zoom's
/// level, rounded to the tile's pixel grid, or a clip point on the margin around the tile.
async fn assert_zone_safe(hub: &Hub, z: u8, x: u32, y: u32, segments: &[SegmentKey]) {
    let vertices: Vec<(i32, i32)> = day_vertices(hub, level_for_zoom(z))
        .await
        .iter()
        .map(|&[lon, lat]| {
            let (nx, ny) = normalised(lat, lon).unwrap();
            tile_pixel(nx, ny, z, x, y)
        })
        .collect();
    for s in segments {
        for p in [(s.x1, s.y1), (s.x2, s.y2)] {
            let p = (i32::from(p.0), i32::from(p.1));
            let margin = CLIP_MARGIN as i32;
            let clipped = [p.0, p.1]
                .iter()
                .any(|&v| v == -margin || v == 512 + margin);
            assert!(
                clipped || vertices.contains(&p),
                "z{z}: {p:?} is not a day vertex"
            );
        }
    }
}

#[tokio::test]
async fn tiles_need_the_bearer_and_a_valid_key_and_answer_empty_tiles_cheaply() {
    let hub = Hub::start("tiles-auth").await;
    let r = send(&hub, "GET", "/v1/tiles/2/1/1", false, &[]).await;
    assert_eq!(r.status, 401);
    let r = send(
        &hub,
        "GET",
        "/v1/tiles/2/1/1",
        false,
        &[("Authorization", "Bearer 0000")],
    )
    .await;
    assert_eq!(r.status, 401);
    for bad in [
        "/v1/tiles/1/0/0",
        "/v1/tiles/17/0/0",
        "/v1/tiles/2/4/0",
        "/v1/tiles/2/0/4",
        "/v1/tiles/2/x/0",
        "/v1/tiles/2/-1/0",
    ] {
        let r = send(&hub, "GET", bad, true, &[]).await;
        assert_eq!(r.status, 400, "{bad}");
        assert!(
            String::from_utf8_lossy(&r.body).contains("\"invalid_query\""),
            "{bad}"
        );
    }
    // An empty area: the 8-byte payload with a strong tag, a 304 on revalidation, nothing stored.
    let r = tile(&hub, 2, 1, 1).await;
    assert_eq!(r.body, empty_payload());
    let tag = r.etag.unwrap();
    assert!(tag.starts_with('"') && tag.len() == 34);
    let r = send(
        &hub,
        "GET",
        "/v1/tiles/2/1/1",
        true,
        &[("If-None-Match", &tag)],
    )
    .await;
    assert_eq!((r.status, r.body.len()), (304, 0));
    assert_eq!(r.etag.as_deref(), Some(tag.as_str()));
    assert_eq!(count(&hub, "SELECT count(*) FROM tiles"), 0);
}

#[tokio::test]
async fn tiles_build_from_day_geometry_revalidate_without_rebuilding_and_follow_ingest_and_delete()
{
    let hub = Hub::start("tiles-life").await;
    hub.ingest(&features(&track("phone", LAT, LON, 30), None))
        .await;

    // Built from the day geometry, at three zoom bands; every endpoint is a day vertex.
    let z = 13;
    let (x, y) = tile_of(LAT, LON + 0.01, z);
    let first = tile(&hub, z, x, y).await;
    let segments = decode(&first.body).unwrap();
    assert!(!segments.is_empty());
    assert_zone_safe(&hub, z, x, y, &segments).await;
    for z2 in [8u8, 10, 16] {
        let (x2, y2) = tile_of(LAT, LON + 0.01, z2);
        let r = tile(&hub, z2, x2, y2).await;
        let s = decode(&r.body).unwrap();
        assert!(!s.is_empty(), "z{z2}");
        assert_zone_safe(&hub, z2, x2, y2, &s).await;
    }
    assert_eq!(count(&hub, "SELECT count(*) FROM tiles"), 4);
    assert_eq!(count(&hub, "SELECT count(*) FROM day_bounds"), 1);
    let tag = first.etag.clone().unwrap();

    // A 304 and a current tile are answered from the validator and the stored row: a payload
    // planted in the store comes back unchanged, so nothing was rebuilt.
    // The store holds payload v2; a v1 reply is its segments alone.
    let planted: Vec<u8> = [2u8, 0, 0, 0, 0, 0, 0, 0].to_vec();
    hub.db()
        .execute(
            "UPDATE tiles SET payload = ?1 WHERE z = ?2",
            rusqlite::params![planted, z],
        )
        .unwrap();
    let path = format!("/v1/tiles/{z}/{x}/{y}");
    let r = send(&hub, "GET", &path, true, &[("If-None-Match", &tag)]).await;
    assert_eq!(r.status, 304);
    let r = tile(&hub, z, x, y).await;
    assert_eq!(
        (r.body.clone(), r.etag.clone()),
        (empty_payload(), Some(tag.clone()))
    );

    // Another day far away touches neither the tag nor the stored tile.
    let mut far = track("phone", LAT + 5.0, LON + 5.0, 5);
    for p in &mut far {
        let t = ts_ms(p) - 86_400_000;
        p.timestamp = format_utc_ms(t);
    }
    hub.ingest(&features(&far, None)).await;
    // Looked at before any read could build it again: the planted row is still there.
    let stored: Vec<u8> = hub
        .db()
        .query_row("SELECT payload FROM tiles WHERE z = ?1", [z], |r| r.get(0))
        .expect("distant ingest evicted the tile");
    assert_eq!(stored, planted, "distant ingest rebuilt the tile");
    let r = tile(&hub, z, x, y).await;
    assert_eq!(
        (r.body, r.etag.as_deref()),
        (empty_payload(), Some(tag.as_str()))
    );
    assert_eq!(count(&hub, "SELECT count(*) FROM tiles"), 4);

    // More points on the day drop every tile it touched; the next read builds the tile again.
    let mut more = track("phone", LAT, LON + 0.03, 5);
    for p in &mut more {
        let t = ts_ms(p) + 3_600_000;
        p.timestamp = format_utc_ms(t);
    }
    hub.ingest(&features(&more, None)).await;
    assert_eq!(count(&hub, "SELECT count(*) FROM tiles"), 0);
    let r = tile(&hub, z, x, y).await;
    assert_ne!(r.etag.as_deref(), Some(tag.as_str()));
    let rebuilt = decode(&r.body).unwrap();
    assert!(segments.iter().all(|s| rebuilt.contains(s)));
    assert_zone_safe(&hub, z, x, y, &rebuilt).await;

    // Deleting the day leaves no trace of it: no stored tile, no bounds, an empty tile.
    let r = send(&hub, "DELETE", &format!("/v1/days/{DAY}"), true, &[]).await;
    assert_eq!(r.status, 200);
    assert_eq!(count(&hub, "SELECT count(*) FROM tiles"), 0);
    assert_eq!(
        count(
            &hub,
            &format!("SELECT count(*) FROM day_bounds WHERE day = '{DAY}'")
        ),
        0
    );
    let r = tile(&hub, z, x, y).await;
    assert_eq!(r.body, empty_payload());
    assert_eq!(count(&hub, "SELECT count(*) FROM tiles"), 0);
}

#[tokio::test]
async fn tiles_follow_an_import_undo_and_a_tombstone_without_a_row() {
    let hub = Hub::start("tiles-keys").await;
    let points = track("gpx", LAT, LON, 20);
    hub.ingest(&features(&points, Some(RUN))).await;
    let z = 14;
    let (x, y) = tile_of(LAT, LON + 0.005, z);
    let before = tile(&hub, z, x, y).await;
    let before_segments = decode(&before.body).unwrap();
    assert!(!before_segments.is_empty());

    // Undo three points in the middle of the run: the tile drops and comes back without them.
    let ts: Vec<String> = points[4..7]
        .iter()
        .map(|p| format!("\"{}\"", format_utc_ms(ts_ms(p))))
        .collect();
    let body = format!(
        r#"{{"source":"gpx","run":"{RUN}","timestamps":[{}]}}"#,
        ts.join(",")
    );
    let r = send_body(&hub, "POST", "/v1/points/delete-keys", true, &[], &body).await;
    assert_eq!(r.status, 200, "{}", String::from_utf8_lossy(&r.body));
    assert_eq!(count(&hub, "SELECT count(*) FROM tiles"), 0);
    let after = tile(&hub, z, x, y).await;
    assert_ne!(after.etag, before.etag);
    let after_segments = decode(&after.body).unwrap();
    assert_ne!(after_segments, before_segments);
    assert_zone_safe(&hub, z, x, y, &after_segments).await;

    // The next key to go lies east of that tile, in its neighbour, which draws points 7 to 19
    // unbroken until then.
    let (gx, gy) = tile_of(LAT, LON + 0.0105, z);
    assert_eq!((gx, gy), (x + 1, y));
    let pixel = |i: usize| {
        let (nx, ny) = normalised(points[i].lat, points[i].lon).unwrap();
        tile_pixel(nx, ny, z, gx, gy)
    };
    let row = pixel(7).1;
    let joined = tile(&hub, z, gx, gy).await;
    assert_eq!(
        stretches(&decode(&joined.body).unwrap(), row),
        [(pixel(7).0, pixel(19).0)]
    );

    // A key with no stored row between two remaining points still breaks the line there, so the
    // tile changes again.
    let gap = format_utc_ms(ts_ms(&points[10]) + 10_000);
    let body = format!(r#"{{"source":"gpx","run":"{RUN}","timestamps":["{gap}"]}}"#);
    let r = send_body(&hub, "POST", "/v1/points/delete-keys", true, &[], &body).await;
    assert_eq!(r.status, 200, "{}", String::from_utf8_lossy(&r.body));
    let last = tile(&hub, z, x, y).await;
    assert_ne!(last.etag, after.etag);
    assert_zone_safe(&hub, z, x, y, &decode(&last.body).unwrap()).await;

    // The neighbour holds both surviving stretches and nothing between them, in v1 (the default
    // and by name) and in v2.
    let split = [(pixel(7).0, pixel(10).0), (pixel(11).0, pixel(19).0)];
    let broken = tile(&hub, z, gx, gy).await;
    assert_ne!(broken.etag, joined.etag);
    assert_eq!(stretches(&decode(&broken.body).unwrap(), row), split);
    let path = format!("/v1/tiles/{z}/{gx}/{gy}");
    let v1 = send(&hub, "GET", &format!("{path}?v=1"), true, &[]).await;
    assert_eq!(stretches(&decode(&v1.body).unwrap(), row), split);
    let v2 = send(&hub, "GET", &format!("{path}?v=2"), true, &[]).await;
    let keys: Vec<SegmentKey> = decode_v2(&v2.body)
        .expect("payload v2")
        .segments
        .iter()
        .map(|(k, _)| *k)
        .collect();
    assert_eq!(stretches(&keys, row), split);
}

// ------------------------------------------------------------------ review round (V11-HUB-TILES)

/// 12:00:00 UTC on `DAY`.
const NOON: i64 = T0 + 3_600_000;

/// A GPX point of run `RUN` at `NOON + secs`, with its UTC offset in minutes.
fn gpx_at(secs: i64, offset_min: i32, lat: f64, lon: f64) -> Point {
    let mut p = phone_point(NOON + secs * 1000, lat, lon);
    p.source = "gpx".into();
    p.utc_offset_min = offset_min;
    p
}

/// The review's history: two points of `DAY` at offset +00:00 inside the watched tile, at 12:00:00
/// and 12:00:40 UTC, and two far points of the same source at 12:00:10 (offset -14:00, local 13
/// June) and 12:00:30 (offset +14:00, local 15 June); with `middle`, also a point at 12:00:20
/// (offset -14:00, local 13 June) far from both.
async fn offset_history(hub: &Hub, middle: bool) -> (u8, u32, u32, Raw) {
    let mut points = vec![
        gpx_at(0, 0, LAT, LON),
        gpx_at(40, 0, LAT, LON + 0.001),
        gpx_at(10, -840, 52.5, 24.0),
        gpx_at(30, 840, 52.5, 24.0),
    ];
    if middle {
        points.push(gpx_at(20, -840, 57.5, 29.0));
    }
    hub.ingest(&features(&points, Some(RUN))).await;
    let z = 13;
    let (x, y) = tile_of(LAT, LON + 0.0005, z);
    assert_eq!((x, y), (4528, 2864));
    let r = tile(hub, z, x, y).await;
    assert_eq!(
        decode(&r.body).unwrap().len(),
        1,
        "the 14 June edge is drawn"
    );
    (z, x, y, r)
}

/// The watched tile no longer revalidates with its old tag and no longer draws the edge.
async fn assert_edge_gone(hub: &Hub, (z, x, y): (u8, u32, u32), before: &Raw, what: &str) {
    let tag = before.etag.clone().unwrap();
    let path = format!("/v1/tiles/{z}/{x}/{y}");
    hub.warm();
    let r = send(hub, "GET", &path, true, &[("If-None-Match", &tag)]).await;
    assert_eq!(r.status, 200, "{what}: the old tag still revalidates");
    assert_ne!(r.etag.as_deref(), Some(tag.as_str()), "{what}");
    assert_eq!(
        r.body,
        empty_payload(),
        "{what}: the split edge is still drawn"
    );
}

async fn delete_keys(hub: &Hub, secs: i64) {
    let ts = format_utc_ms(NOON + secs * 1000);
    let body = format!(r#"{{"source":"gpx","run":"{RUN}","timestamps":["{ts}"]}}"#);
    let r = send_body(hub, "POST", "/v1/points/delete-keys", true, &[], &body).await;
    assert_eq!(r.status, 200, "{}", String::from_utf8_lossy(&r.body));
}

#[tokio::test]
async fn tiles_follow_a_tombstone_that_splits_a_day_of_another_offset() {
    let hub = Hub::start("tiles-split-key").await;
    let (z, x, y, before) = offset_history(&hub, false).await;
    // The key between the two 14 June points has no row; its stored neighbours lie on 13 and 15
    // June, but the line it splits is 14 June's.
    delete_keys(&hub, 20).await;
    assert_edge_gone(&hub, (z, x, y), &before, "tombstone without a row").await;
}

#[tokio::test]
async fn tiles_follow_every_deletion_path_that_splits_a_day_of_another_offset() {
    for (tag, what) in [
        ("tiles-split-day", "delete-day"),
        ("tiles-split-area", "delete-area"),
        ("tiles-split-undo", "import undo"),
    ] {
        let hub = Hub::start(tag).await;
        let (z, x, y, before) = offset_history(&hub, true).await;
        let r = match what {
            "delete-day" => send(&hub, "DELETE", "/v1/days/2026-06-13", true, &[]).await,
            "delete-area" => {
                let body = r#"{"lat":57.5,"lon":29.0,"radius_m":10}"#;
                send_body(&hub, "POST", "/v1/points/delete-area", true, &[], body).await
            }
            _ => {
                delete_keys(&hub, 20).await;
                Raw {
                    status: 200,
                    etag: None,
                    cache_control: None,
                    body: Vec::new(),
                }
            }
        };
        assert_eq!(
            r.status,
            200,
            "{what}: {}",
            String::from_utf8_lossy(&r.body)
        );
        assert_edge_gone(&hub, (z, x, y), &before, what).await;
    }
}

#[tokio::test]
async fn tiles_revalidate_and_answer_other_tiles_without_building_any_day() {
    let hub = Hub::start("tiles-cheap").await;
    let (z, x, y, before) = offset_history(&hub, false).await;
    let tag = before.etag.clone().unwrap();
    // A new day far away (two points near (52.5, 24) on 16 June).
    let mut far = vec![
        gpx_at(2 * 86_400, 60, 52.5, 24.0),
        gpx_at(2 * 86_400 + 20, 60, 52.5, 24.001),
    ];
    for p in &mut far {
        p.source = "phone".into();
    }
    hub.ingest(&features(&far, None)).await;
    let new_day = "SELECT count(*) FROM day_geometry WHERE day = '2026-06-16'";
    let all_days = "SELECT count(*) FROM day_geometry";
    let built = count(&hub, all_days);
    // A conditional GET of the cached tile: 304, and the new day's geometry is not built.
    let path = format!("/v1/tiles/{z}/{x}/{y}");
    let r = send(&hub, "GET", &path, true, &[("If-None-Match", &tag)]).await;
    assert_eq!(r.status, 304);
    assert_eq!(count(&hub, new_day), 0, "a 304 built the new day");
    // An ocean tile and an empty one build nothing either.
    for (z, x, y) in [(6u8, 20u32, 30u32), (13, 100, 100)] {
        assert_eq!(tile_cold(&hub, z, x, y).await.body, empty_payload());
    }
    assert_eq!(
        count(&hub, all_days),
        built,
        "a read built a day no requested tile shows"
    );
    // The tile search goes through the R*Tree index, not a scan of every day.
    let plan: Vec<String> = {
        let db = hub.db();
        let mut stmt = db
            .prepare(&format!(
                "EXPLAIN QUERY PLAN {}",
                hub::store::tiles::TOUCHING_SQL
            ))
            .unwrap();
        stmt.query_map(rusqlite::params![0.0, 1.0, 0.0, 1.0], |r| r.get(3))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    };
    assert!(
        plan.iter()
            .any(|d| d.contains("VIRTUAL TABLE INDEX") && !d.ends_with(':')),
        "{plan:?}"
    );
}

#[tokio::test]
async fn tiles_an_empty_tile_inside_a_days_box_but_away_from_its_tracks_builds_nothing() {
    // Review input, scaled down: on each of 30 days, one track near (0, -19) and another near
    // (0, +19). The overall box of every day spans tile 13/4096/4096 at (0, 0), which no track
    // touches; the read must not build any day's geometry.
    let hub = Hub::start("tiles-between-tracks").await;
    let mut points = Vec::new();
    for d in 0..30i64 {
        let start = T0 + d * 86_400_000;
        for (k, lon) in [(0i64, -19.0), (1, 19.0)] {
            for i in 0..3i64 {
                let t = start + k * 3_600_000 + i * 20_000;
                points.push(phone_point(t, 0.0, lon + i as f64 * 0.001));
            }
        }
    }
    hub.ingest(&features(&points, None)).await;
    assert_eq!(count(&hub, "SELECT count(*) FROM day_geometry"), 0);
    assert_eq!(
        tile_cold(&hub, 13, 4_096, 4_096).await.body,
        empty_payload()
    );
    assert_eq!(
        count(&hub, "SELECT count(*) FROM day_geometry"),
        0,
        "an empty tile built the geometry of days whose tracks are far from it"
    );
    // A tile on one of the tracks still draws it.
    let (x, y) = tile_of(0.0, 19.001, 13);
    assert!(!decode(&tile(&hub, 13, x, y).await.body).unwrap().is_empty());
}

#[tokio::test]
async fn tiles_boxes_hold_a_long_segment_at_high_latitude_and_match_a_retake() {
    // A 4.65 km segment from (84, 10) to (84, 10.4) across several 1/8-degree cells is drawn on
    // the z16 tile at its middle, which is near neither endpoint's cell.
    let hub = Hub::start("tiles-long-boxes").await;
    let points = vec![
        phone_point(T0, 84.0, 10.0),
        phone_point(T0 + 20_000, 84.0, 10.4),
    ];
    hub.ingest(&features(&points, None)).await;
    let (x, y) = tile_of(84.0, 10.2, 16);
    assert_eq!(decode(&tile(&hub, 16, x, y).await.body).unwrap().len(), 1);
    // The boxes the insert trigger widened are the boxes the deletion paths take again.
    let rows = |db: &rusqlite::Connection| -> Vec<(i64, f64, f64, f64, f64)> {
        let mut stmt = db
            .prepare("SELECT id, min_lon, max_lon, min_lat, max_lat FROM day_bounds ORDER BY id")
            .unwrap();
        stmt.query_map([], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
        })
        .unwrap()
        .map(Result::unwrap)
        .collect()
    };
    let db = hub.db();
    let before = rows(&db);
    assert_eq!(before.len(), 2, "one box per cell");
    let day: String = db
        .query_row("SELECT day FROM points LIMIT 1", [], |r| r.get(0))
        .unwrap();
    hub::store::tiles::retake_bounds(&db, &day).unwrap();
    assert_eq!(rows(&db), before);
}

#[tokio::test]
async fn tiles_follow_a_tombstone_on_the_last_day_of_year_9999() {
    // Review input: a GPX edge from 9999-12-31T11:59:40Z to 12:00:20Z and the missing noon key
    // tombstoned. The day scan must reach 31 December although "10000-01-01" sorts first as text.
    let hub = Hub::start("tiles-year-9999").await;
    let noon: i64 = 253_402_257_600_000;
    assert_eq!(format_utc_ms(noon), "9999-12-31T12:00:00Z");
    let points: Vec<Point> = [(-20i64, LON), (20, LON + 0.001)]
        .iter()
        .map(|&(secs, lon)| {
            let mut p = phone_point(noon + secs * 1000, LAT, lon);
            p.source = "gpx".into();
            p.utc_offset_min = 0;
            p
        })
        .collect();
    hub.ingest(&features(&points, Some(RUN))).await;
    let z = 13;
    let (x, y) = tile_of(LAT, LON + 0.0005, z);
    let before = tile(&hub, z, x, y).await;
    assert_eq!(decode(&before.body).unwrap().len(), 1, "the edge is drawn");
    let body = format!(
        r#"{{"source":"gpx","run":"{RUN}","timestamps":["{}"]}}"#,
        format_utc_ms(noon)
    );
    let r = send_body(&hub, "POST", "/v1/points/delete-keys", true, &[], &body).await;
    assert_eq!(r.status, 200, "{}", String::from_utf8_lossy(&r.body));
    assert_edge_gone(&hub, (z, x, y), &before, "tombstone on 9999-12-31").await;
}

/// The phone refuses a whole tile whose day list names a day before 0001-01-01, so a day an older
/// hub stored there must not take the other days of the tile with it.
#[tokio::test]
async fn tiles_leave_out_a_day_the_phone_cannot_name() {
    let hub = Hub::start("tiles-year-0").await;
    hub.ingest(&features(&track("phone", LAT, LON, 5), None))
        .await;
    // The same route at noon on 0000-06-14, straight into the store.
    let noon = hub::geo::parse_date("0000-06-14").unwrap() * 86_400_000 + 43_200_000;
    for i in 0..5i64 {
        hub.db()
            .execute(
                "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon,
                 horizontal_accuracy, speed, course, source, synthetic, break_before, keep)
                 VALUES ('d', ?1, 0, '0000-06-14', ?2, ?3, 5.0, 5.0, -1.0, 'phone', 0, 0, 0)",
                rusqlite::params![noon + i * 20_000, LAT, LON + i as f64 * 0.001],
            )
            .unwrap();
    }
    hub.warm();
    let z = 14;
    let (x, y) = tile_of(LAT, LON + 0.002, z);
    let r = send(
        &hub,
        "GET",
        &format!("/v1/tiles/{z}/{x}/{y}?v=2"),
        true,
        &[],
    )
    .await;
    assert!(r.etag.is_some());
    let tile = decode_v2(&r.body).expect("payload v2");
    assert_eq!(tile.days, [DAY]);
    assert!(tile.segments.iter().all(|(_, meta)| meta.weight == 1));
}

// ------------------------------------------------------------------ review round 3 (V11-HUB-TILES)

#[tokio::test]
async fn tiles_never_build_cold_days_on_a_read_and_the_warmer_makes_them_final() {
    // Review input, fewer points per day: on each of 5,000 days a route at latitudes -0.02 to
    // -0.01 and longitudes 0.060 to 0.061, whose boxes all reach empty tile 13/4096/4096. The days
    // are written straight to the store, so they are all cold and nothing nudged the warmer.
    const DAYS: i64 = 5_000;
    const PER_DAY: i64 = 20;
    let hub = Hub::start_with("tiles-cold-days", true).await;
    {
        let mut db = hub.db();
        let tx = db.transaction().unwrap();
        for d in 0..DAYS {
            for i in 0..PER_DAY {
                let f = i as f64 / (PER_DAY - 1) as f64;
                let p = hub::store::points::NewPoint {
                    device_id: "cold".into(),
                    ts_ms: T0 - d * 86_400_000 + i * 20_000,
                    utc_offset_min: 0,
                    lat: -0.02 + 0.01 * f,
                    lon: 0.060 + 0.001 * f,
                    altitude: None,
                    horizontal_accuracy: 5.0,
                    speed: 2.0,
                    course: -1.0,
                    source: hub::store::points::Source::Phone,
                    event: None,
                    synthetic: false,
                    break_before: false,
                    keep: false,
                    import_run: None,
                };
                hub::store::points::insert_point(&tx, &p).unwrap();
            }
        }
        tx.commit().unwrap();
    }
    let geometry = "SELECT count(*) FROM day_geometry WHERE level = 0";
    assert_eq!(count(&hub, geometry), 0);
    let (z, x, y) = (13u8, 4_096u32, 4_096u32);
    assert_eq!(
        hub::store::tiles::touching(&hub.db(), z, x, y)
            .unwrap()
            .len(),
        DAYS as usize,
        "every day's box reaches the tile"
    );

    // Cold: the read builds nothing, answers at once with what is warm (nothing here), and is
    // marked as not final: no tag, not to be stored.
    let started = std::time::Instant::now();
    let r = tile_cold(&hub, z, x, y).await;
    let took = started.elapsed();
    assert_eq!(r.body, empty_payload());
    assert_eq!(r.etag, None, "a reply with cold days must not carry a tag");
    assert_eq!(r.cache_control.as_deref(), Some("no-store"));
    assert!(
        took < std::time::Duration::from_secs(2),
        "cold read took {took:?}"
    );
    assert!(
        count(&hub, geometry) < DAYS,
        "the read built the days instead of the warmer"
    );
    assert_eq!(count(&hub, "SELECT count(*) FROM tiles"), 0);

    // The read nudged the warmer, which builds every day in bounded steps.
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(120);
    while count(&hub, geometry) < DAYS {
        assert!(
            std::time::Instant::now() < deadline,
            "the warmer did not warm every day"
        );
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }

    // Warm: the same tile is final and cacheable, and revalidates.
    let r = tile_cold(&hub, z, x, y).await;
    assert_eq!(r.body, empty_payload());
    assert_eq!(r.cache_control, None);
    let tag = r.etag.expect("a warm tile carries a tag");
    let path = format!("/v1/tiles/{z}/{x}/{y}");
    let r = send(&hub, "GET", &path, true, &[("If-None-Match", &tag)]).await;
    assert_eq!(r.status, 304);
    // The tile on the route draws it.
    let (x, y) = tile_of(-0.015, 0.0605, z);
    let r = tile_cold(&hub, z, x, y).await;
    assert!(r.etag.is_some());
    assert!(!decode(&r.body).unwrap().is_empty());
}

#[tokio::test]
async fn tiles_polar_boxes_do_not_span_every_longitude() {
    // Review input, fewer days: a daily route from (85.02, 10) to (85.03, 10.001). Empty tile
    // 16/50000/0 lies near 94.66 E at the top edge of the map and must find no day.
    let hub = Hub::start("tiles-polar").await;
    let mut points = Vec::new();
    for d in 0..50i64 {
        let t = T0 - d * 86_400_000;
        points.push(phone_point(t, 85.02, 10.0));
        points.push(phone_point(t + 20_000, 85.03, 10.001));
    }
    // A route wholly beyond the map's 85.05-degree edge is not drawn and has no box.
    points.push(phone_point(T0 + 60_000, 85.2, 50.0));
    points.push(phone_point(T0 + 80_000, 85.21, 50.001));
    hub.ingest(&features(&points, None)).await;
    let db = hub.db();
    assert_eq!(
        hub::store::tiles::touching(&db, 16, 50_000, 0).unwrap(),
        Vec::new()
    );
    let wide: i64 = db
        .query_row(
            "SELECT count(*) FROM day_bounds WHERE max_lon - min_lon > 2 OR min_lat > 85.1",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(wide, 0);
    assert_eq!(tile(&hub, 16, 50_000, 0).await.body, empty_payload());
    // The route is still drawn on its own tile; the one beyond the edge is not drawn on the top
    // row it would collapse onto.
    let (x, y) = tile_of(85.025, 10.0005, 16);
    assert!(!decode(&tile(&hub, 16, x, y).await.body).unwrap().is_empty());
    let (x, y) = tile_of(85.2, 50.0005, 13);
    assert_eq!(y, 0);
    assert_eq!(tile(&hub, 13, x, y).await.body, empty_payload());
}

/// `n` points every `step_s` seconds from 08:00 UTC `days_before` days before `DAY`, 0.001 degrees
/// of longitude apart going east from `(lat, LON)`.
fn paced_track(lat: f64, n: i64, step_s: i64, days_before: i64) -> Vec<Point> {
    let start = T0 - 3 * 3_600_000 - days_before * 86_400_000;
    (0..n)
        .map(|i| phone_point(start + i * step_s * 1_000, lat, LON + i as f64 * 0.001))
        .collect()
}

#[tokio::test]
async fn tiles_v2_carries_the_newest_day_speed_bin_and_weight_per_segment_and_v1_stays() {
    let hub = Hub::start("tiles-v2").await;
    // `DAY` fast (75 m in 4 s) on the south line, the day before slow (75 m in 20 s) on a line
    // 0.002 degrees north, and the day before that again on the south line, slower still: the
    // south segments carry `DAY`, the newest day that drew them.
    hub.ingest(&features(&paced_track(LAT, 20, 4, 0), None))
        .await;
    hub.ingest(&features(&paced_track(LAT + 0.002, 20, 20, 1), None))
        .await;
    hub.ingest(&features(&paced_track(LAT, 20, 60, 2), None))
        .await;
    hub.warm();
    let z = 14;
    let (x, y) = tile_of(LAT, LON + 0.005, z);
    let path = format!("/v1/tiles/{z}/{x}/{y}");
    let v2 = send(&hub, "GET", &format!("{path}?v=2"), true, &[]).await;
    assert_eq!(v2.status, 200);
    let decoded = decode_v2(&v2.body).expect("payload v2");
    assert_eq!(decoded.days, vec![DAY.to_owned(), "2026-06-13".to_owned()]);
    let (nx, south) = normalised(LAT, LON + 0.005).unwrap();
    let south_row = tile_pixel(nx, south, z, x, y).1;
    let metres = 0.001 * 111_320.0 * LAT.to_radians().cos();
    for (key, meta) in &decoded.segments {
        let on_south = (i32::from(key.y1) - south_row).abs() <= 1;
        let (day, speed) = if on_south {
            (0, metres / 4.0)
        } else {
            (1, metres / 20.0)
        };
        assert_eq!(meta.day, day, "{key:?}");
        assert_eq!(meta.speed, speed_bin(Some(speed)), "{key:?}");
        assert_ne!(meta.speed, NO_SPEED);
        // The south line was drawn on two days, the north one on one.
        assert_eq!(meta.weight, if on_south { 2 } else { 1 }, "{key:?}");
    }
    assert!(decoded.segments.iter().any(|(_, m)| m.day == 1));
    assert_ne!(
        speed_bin(Some(metres / 4.0)),
        speed_bin(Some(metres / 20.0))
    );

    // v1 is the same segments alone, with its own tag; each tag revalidates only its version.
    let v1 = send(&hub, "GET", &path, true, &[]).await;
    let v1_explicit = send(&hub, "GET", &format!("{path}?v=1"), true, &[]).await;
    assert_eq!(v1.body, v1_explicit.body);
    assert_eq!(v1.etag, v1_explicit.etag);
    let requested = (u32::from(z), x, y);
    for body in [&v1.body, &v1_explicit.body, &v2.body] {
        assert_eq!(payload_key(body), requested);
        // A copy with any one coordinate changed names another tile, though its segments read
        // the same.
        for at in [8, 12, 16] {
            let mut other = body.clone();
            other[at] ^= 1;
            assert_ne!(payload_key(&other), requested);
        }
    }
    let keys: Vec<SegmentKey> = decoded.segments.iter().map(|(k, _)| *k).collect();
    assert_eq!(decode(&v1.body).unwrap(), keys);
    let (t1, t2) = (v1.etag.clone().unwrap(), v2.etag.clone().unwrap());
    assert_ne!(t1, t2);
    let r = send(
        &hub,
        "GET",
        &format!("{path}?v=2"),
        true,
        &[("If-None-Match", &t2)],
    )
    .await;
    assert_eq!(r.status, 304);
    let r = send(
        &hub,
        "GET",
        &format!("{path}?v=2"),
        true,
        &[("If-None-Match", &t1)],
    )
    .await;
    assert_eq!((r.status, r.body.clone()), (200, v2.body.clone()));
    let r = send(&hub, "GET", &path, true, &[("If-None-Match", &t2)]).await;
    assert_eq!((r.status, r.body.clone()), (200, v1.body.clone()));
    assert_eq!(
        count(&hub, "SELECT count(*) FROM tiles"),
        1,
        "one stored row serves both"
    );

    // An empty tile in v2, and a version the hub does not know.
    let r = send(&hub, "GET", "/v1/tiles/2/0/0?v=2", true, &[]).await;
    assert_eq!(r.body, empty_payload_version(2));
    for q in ["v=3", "v=2&x=1", "format=2"] {
        let r = send(&hub, "GET", &format!("{path}?{q}"), true, &[]).await;
        assert_eq!(r.status, 400, "{q}");
    }

    // A cold day and no stored tile: v2 is partial too, untagged and no-store.
    hub.db()
        .execute_batch("DELETE FROM day_geometry; DELETE FROM tiles;")
        .unwrap();
    let r = send(&hub, "GET", &format!("{path}?v=2"), true, &[]).await;
    assert_eq!(r.status, 200);
    assert!(r.etag.is_none());
    assert_eq!(r.cache_control.as_deref(), Some("no-store"));
    assert!(decode_v2(&r.body).is_some());
}

#[derive(serde::Deserialize)]
struct Summary {
    revision: String,
    deletions: u64,
    days: Option<DayBits>,
    day_count: u64,
    vertices: u64,
    points: u64,
    cold: u64,
    bounds: Option<Bounds>,
}

#[derive(serde::Deserialize)]
struct DayBits {
    first: String,
    span: usize,
    bits: String,
}

#[derive(serde::Deserialize)]
struct Bounds {
    west: f64,
    south: f64,
    east: f64,
    north: f64,
}

fn summary_of(r: &Raw) -> Summary {
    assert_eq!(r.status, 200, "{}", String::from_utf8_lossy(&r.body));
    axum::Json::<Summary>::from_bytes(&r.body).unwrap().0
}

/// Standard base64 with padding, decoded.
fn unbase64(s: &str) -> Vec<u8> {
    let value = |c: u8| match c {
        b'A'..=b'Z' => c - b'A',
        b'a'..=b'z' => c - b'a' + 26,
        b'0'..=b'9' => c - b'0' + 52,
        b'+' => 62,
        b'/' => 63,
        _ => panic!("not base64: {}", c as char),
    };
    assert_eq!(s.len() % 4, 0, "padded");
    let mut out = Vec::new();
    for chunk in s.as_bytes().chunks(4) {
        let pad = chunk.iter().filter(|&&c| c == b'=').count();
        let n = chunk[..4 - pad]
            .iter()
            .fold(0u32, |n, &c| n << 6 | u32::from(value(c)))
            << (6 * pad);
        for i in 0..3 - pad {
            out.push((n >> (16 - 8 * i)) as u8);
        }
    }
    out
}

/// The listed days of a summary, ascending: bit `i` (byte `i / 8`, least significant bit first)
/// is day `first + i`.
fn listed_days(v: &Summary) -> Vec<String> {
    let Some(d) = &v.days else {
        return Vec::new();
    };
    let bytes = unbase64(&d.bits);
    assert_eq!(bytes.len(), d.span.div_ceil(8));
    let first = hub::geo::parse_date(&d.first).unwrap();
    (0..d.span)
        .filter(|i| bytes[i / 8] >> (i % 8) & 1 == 1)
        .map(|i| format_utc_ms((first + i as i64) * 86_400_000)[..10].to_owned())
        .collect()
}

/// One point on each of `days` (UTC days since 1970) straight into the database, at `(lat, lon)`.
fn insert_days(hub: &Hub, days: impl Iterator<Item = i64>, lat: f64, lon: f64) {
    let mut conn = hub.db();
    let tx = conn.transaction().unwrap();
    {
        let mut stmt = tx
            .prepare(
                "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon,
                 horizontal_accuracy, speed, course, source, synthetic, break_before, keep)
                 VALUES ('d', ?1, 0, ?2, ?3, ?4, 5.0, 5.0, -1.0, 'phone', 0, 0, 0)",
            )
            .unwrap();
        for d in days {
            let ts = d * 86_400_000 + 43_200_000;
            stmt.execute(rusqlite::params![ts, &format_utc_ms(ts)[..10], lat, lon])
                .unwrap();
        }
    }
    tx.commit().unwrap();
}

/// B3b and B3 final: the tile summary gives a tile-mode client the day bitmap, the counts, a
/// revision and the bounds in a small reply, so it never reads the whole-history tracks.
#[tokio::test]
async fn tiles_summary_lists_days_vertices_bounds_and_a_revision_that_follows_ingest() {
    let hub = Hub::start("tiles-summary").await;
    let r = send(&hub, "GET", "/v1/tiles/summary", false, &[]).await;
    assert_eq!(r.status, 401);
    let r = send(&hub, "GET", "/v1/tiles/summary?v=2", true, &[]).await;
    assert_eq!(r.status, 400);

    // No points: no days, no counts, no bounds.
    let empty = summary_of(&send(&hub, "GET", "/v1/tiles/summary", true, &[]).await);
    assert!(empty.days.is_none());
    assert_eq!(
        (empty.day_count, empty.vertices, empty.points, empty.cold),
        (0, 0, 0, 0)
    );
    assert_eq!(empty.deletions, 0);
    assert!(empty.bounds.is_none());
    assert_eq!(empty.revision.len(), 32);

    hub.ingest(&features(&track("phone", LAT, LON, 30), None))
        .await;
    // Cold: the day is listed with no vertices yet, and counted cold.
    let cold = send(&hub, "GET", "/v1/tiles/summary", true, &[]).await;
    let c = summary_of(&cold);
    assert_eq!((c.day_count, c.vertices, c.points, c.cold), (1, 0, 30, 1));
    hub.warm();
    let first = send(&hub, "GET", "/v1/tiles/summary", true, &[]).await;
    assert_eq!(
        first.cache_control, None,
        "a summary is a plain validated reply"
    );
    let v = summary_of(&first);
    assert_eq!(listed_days(&v), [DAY]);
    let days = v.days.as_ref().unwrap();
    assert_eq!((days.first.as_str(), days.span), (DAY, 1));
    assert_eq!((v.day_count, v.points, v.cold, v.deletions), (1, 30, 0, 0));
    let level3 = day_vertices(&hub, 3).await.len() as u64;
    assert!(level3 > 0);
    assert_eq!(v.vertices, level3);
    let b = v.bounds.as_ref().unwrap();
    assert!(
        b.west <= LON && b.east >= LON + 0.029,
        "{} {}",
        b.west,
        b.east
    );
    assert!(b.south <= LAT && b.north >= LAT, "{} {}", b.south, b.north);
    assert!(
        b.east - b.west < 1.5 && b.north - b.south < 1.0,
        "a box around the points, not the world"
    );
    assert_ne!(v.revision, empty.revision);
    // The warmer building geometry moves the ETag but not the revision, which follows the data.
    assert_eq!(v.revision, c.revision);
    assert_ne!(first.etag, cold.etag);
    let tag = first.etag.clone().unwrap();

    // Unchanged: a 304. A new point on the day moves the revision and the tag.
    let r = send(
        &hub,
        "GET",
        "/v1/tiles/summary",
        true,
        &[("If-None-Match", &tag)],
    )
    .await;
    assert_eq!(
        (r.status, r.body.len(), r.etag.as_deref()),
        (304, 0, Some(tag.as_str()))
    );
    let more: Vec<Point> = (0..2)
        .map(|i| {
            phone_point(
                T0 - 3_600_000 + i * 20_000,
                LAT,
                LON + 0.05 + i as f64 * 0.001,
            )
        })
        .collect();
    hub.ingest(&features(&more, None)).await;
    hub.warm();
    let second = send(
        &hub,
        "GET",
        "/v1/tiles/summary",
        true,
        &[("If-None-Match", &tag)],
    )
    .await;
    assert!(second.body.len() < 1024);
    let v2 = summary_of(&second);
    assert_ne!(v2.revision, v.revision);
    assert_eq!(listed_days(&v2), [DAY]);
    assert_eq!(v2.points, 32);
}

/// B3 final (blocker 5): the deletion counter only rises, whatever removes the points, and every
/// removal moves the revision and the tag.
#[tokio::test]
async fn tiles_summary_deletions_rise_with_every_removal_of_points() {
    let hub = Hub::start("tiles-summary-deletions").await;
    hub.ingest(&features(&track("phone", LAT, LON, 30), None))
        .await;
    hub.warm();
    let before = send(&hub, "GET", "/v1/tiles/summary", true, &[]).await;
    let b = summary_of(&before);
    assert_eq!(b.deletions, 0);
    let r = send(&hub, "DELETE", &format!("/v1/days/{DAY}"), true, &[]).await;
    assert_eq!(r.status, 200);
    let after = send(&hub, "GET", "/v1/tiles/summary", true, &[]).await;
    let a = summary_of(&after);
    assert!(a.deletions >= 30, "{}", a.deletions);
    assert_ne!(a.revision, b.revision);
    assert_ne!(after.etag, before.etag);
    assert!(a.days.is_none() && a.bounds.is_none());
    assert_eq!(a.day_count, 0);
    assert_eq!(a.points, 0);
}

/// B3 final (blocker 6): a long history (20 000 days, one point each, every other day) gives a
/// small body whose bitmap decodes back to exactly the listed days.
#[tokio::test]
async fn tiles_summary_of_twenty_thousand_days_is_small_and_decodes_exactly() {
    let hub = Hub::start("tiles-summary-days").await;
    // 1970-01-01 plus 2 * i days (about 110 years of every other day), and a lone day apart.
    let days: Vec<i64> = (0..20_000i64).map(|i| 2 * i + 3).collect();
    insert_days(&hub, days.iter().copied(), LAT, LON);
    let r = send(&hub, "GET", "/v1/tiles/summary", true, &[]).await;
    assert!(r.body.len() < 16 * 1024, "{} bytes", r.body.len());
    let v = summary_of(&r);
    assert_eq!((v.day_count, v.points, v.cold), (20_000, 20_000, 20_000));
    let expected: Vec<String> = days
        .iter()
        .map(|d| format_utc_ms(d * 86_400_000)[..10].to_owned())
        .collect();
    assert_eq!(listed_days(&v), expected);
    assert_eq!(v.days.as_ref().unwrap().span, 39_999);
}

/// B3 final (blocker 6): the widest span the phone can name (0001-01-01 to 9999-12-31) stays under
/// the 1 MiB cap and decodes to its days. A day before it, stored by an older hub, is left out: the
/// phone would refuse the whole summary.
#[tokio::test]
async fn tiles_summary_at_the_widest_span_stays_under_one_mebibyte() {
    let hub = Hub::start("tiles-summary-extreme").await;
    hub.db()
        .execute_batch(
            "INSERT INTO day_index (day, point_count, generation)
             VALUES ('0000-12-31', 1, 1), ('0001-01-01', 1, 1), ('9999-12-31', 1, 1),
                    ('2026-06-14', 1, 1)",
        )
        .unwrap();
    let r = send(&hub, "GET", "/v1/tiles/summary", true, &[]).await;
    assert!(r.body.len() < 1 << 20, "{} bytes", r.body.len());
    let v = summary_of(&r);
    let span = hub::geo::parse_date("9999-12-31").unwrap()
        - hub::geo::parse_date("0001-01-01").unwrap()
        + 1;
    assert_eq!(v.days.as_ref().unwrap().span as i64, span);
    // The phone's own limit (RouteTileSummary.maxSpan).
    assert_eq!(span, 3_652_059);
    assert_eq!(v.days.as_ref().unwrap().first, "0001-01-01");
    assert_eq!((v.day_count, v.points, v.cold), (3, 3, 3));
    let bytes = unbase64(&v.days.as_ref().unwrap().bits);
    // Padding bits of the last byte included.
    let set: Vec<usize> = (0..bytes.len() * 8)
        .filter(|i| bytes[i / 8] >> (i % 8) & 1 == 1)
        .collect();
    // 0001-01-01, 2026-06-14 and 9999-12-31, the last valid bit.
    assert_eq!(set, [0, 739_780, 3_652_058]);
}

/// B3 final (blocker 7, hub part): a tracks read rebuilds cold days only within a per-request
/// point budget; a day past it is left out and the reply is partial (no ETag, `no-store`).
#[tokio::test]
async fn tracks_read_builds_cold_days_only_within_the_point_budget() {
    let hub = Hub::start("tracks-sync-budget").await;
    let days = ["2026-06-10", "2026-06-11", "2026-06-12"];
    for (i, day) in days.iter().enumerate() {
        let p: Vec<Point> = (0..4)
            .map(|k| {
                phone_point(
                    hub::geo::parse_date(day).unwrap() * 86_400_000 + 43_200_000 + k * 20_000,
                    LAT,
                    LON + i as f64 * 0.5 + k as f64 * 0.001,
                )
            })
            .collect();
        insert_direct(&mut hub.db(), &p, DEVICE);
    }
    // The day index counts 60 000 points on the later two: the first cold day (small) is built,
    // the second fits no more of the 100 000, and so does the third.
    hub.db()
        .execute(
            "UPDATE day_index SET point_count = 60000 WHERE day IN ('2026-06-11', '2026-06-12')",
            [],
        )
        .unwrap();
    let r = send(&hub, "GET", "/v1/tracks?period=all&level=3", true, &[]).await;
    assert_eq!(r.status, 200);
    assert_eq!(r.etag, None, "a partial reply carries no validator");
    assert_eq!(r.cache_control.as_deref(), Some("no-store"));
    assert_eq!(dates_of(&r), ["2026-06-10", "2026-06-11"]);
    let built = |day: &str| {
        count(
            &hub,
            &format!("SELECT count(*) FROM day_geometry WHERE day = '{day}'"),
        )
    };
    assert_eq!(days.map(built), [4, 4, 0]);

    // The boundary: the 4 points of 10 June leave 99 996, which 11 June may fill exactly and
    // not exceed by one. 12 June is too large either way.
    for (points, dates, levels) in [
        (99_996, &days[..2], [4, 4, 0]),
        (99_997, &days[..1], [4, 0, 0]),
    ] {
        hub.db()
            .execute_batch(&format!(
                "DELETE FROM day_geometry;
                 UPDATE day_index SET point_count = {points} WHERE day = '2026-06-11';
                 UPDATE day_index SET point_count = 200000 WHERE day = '2026-06-12';"
            ))
            .unwrap();
        let r = send(&hub, "GET", "/v1/tracks?period=all&level=3", true, &[]).await;
        assert_eq!(
            (r.status, r.etag.as_deref(), r.cache_control.as_deref()),
            (200, None, Some("no-store")),
            "{points}"
        );
        assert_eq!(dates_of(&r), dates, "{points}");
        assert_eq!(days.map(built), levels, "{points}");
    }

    // A single cold day larger than the whole budget is never built on a read.
    hub.db()
        .execute(
            "UPDATE day_index SET point_count = 200000 WHERE day = '2026-06-12'",
            [],
        )
        .unwrap();
    hub.db().execute("DELETE FROM day_geometry", []).unwrap();
    let r = send(
        &hub,
        "GET",
        "/v1/tracks?period=day&at=2026-06-12&level=3",
        true,
        &[],
    )
    .await;
    assert_eq!(
        (r.status, r.etag, r.cache_control.as_deref()),
        (200, None, Some("no-store"))
    );
    assert_eq!(built("2026-06-12"), 0);

    // Warm (the background warmer's work): complete, with its validator, as before.
    hub.warm();
    let r = send(&hub, "GET", "/v1/tracks?period=all&level=3", true, &[]).await;
    assert_eq!(r.status, 200);
    assert!(r.etag.is_some() && r.cache_control.is_none());
    assert_eq!(dates_of(&r), days);
}

/// The dates of a tracks reply, in reply order.
fn dates_of(r: &Raw) -> Vec<String> {
    assert_eq!(r.status, 200, "{}", String::from_utf8_lossy(&r.body));
    let t = axum::Json::<Tracks>::from_bytes(&r.body).unwrap().0;
    t.features.into_iter().map(|f| f.properties.date).collect()
}

/// B3 final: a small cold history is still built on the read and keeps its validator.
#[tokio::test]
async fn tracks_read_of_a_small_cold_history_keeps_its_validator() {
    let hub = Hub::start("tracks-small-cold").await;
    hub.ingest(&features(&track("phone", LAT, LON, 30), None))
        .await;
    let r = send(&hub, "GET", "/v1/tracks?period=all&level=3", true, &[]).await;
    assert_eq!(r.status, 200);
    assert!(r.etag.is_some() && r.cache_control.is_none());
    assert!(String::from_utf8_lossy(&r.body).contains(DAY));
}

// ------------------------------------------------------------------ test support checks

/// The phone's stored output for each shared zone fixture, from the synthetic filter and after
/// the hub has stored it and rebuilt the day.
#[tokio::test]
async fn zone_fixtures_match_the_phone_and_survive_a_rebuild() {
    for case in zone_cases(T0 - 3 * 3_600_000) {
        let name = case.name;
        let start = ts_ms(&case.raw[0]);
        let filtered = zone_filter(&case.raw, &case.zones);
        let got: Vec<_> = filtered
            .iter()
            .map(|p| (ts_ms(p) - start, p.synthetic, p.break_before, p.keep))
            .collect();
        let want: Vec<_> = case
            .expected
            .iter()
            .map(|&(ms, _, synthetic, broken, keep)| (ms, synthetic, broken, keep))
            .collect();
        assert_eq!(got, want, "{name}");
        for (p, &(_, x, ..)) in filtered.iter().zip(&case.expected) {
            let east = hub::geo::project(CASE_CENTRE.0, CASE_CENTRE.1, p.lat, p.lon).0;
            assert!((east - x).abs() < 0.01, "{name}: {east} != {x}");
            assert_eq!(p.lat, CASE_CENTRE.0, "{name}");
        }

        let hub = Hub::start("tiles-zone-fixtures").await;
        hub.ingest(&features(&filtered, None)).await;
        hub.warm();
        // A later point on the same day drops its geometry.
        let later = phone_point(T0, 47.6, 19.0);
        hub.ingest(&features(std::slice::from_ref(&later), None))
            .await;
        hub.warm();
        let stored = hub
            .get(&format!("/v1/days/{DAY}"))
            .await
            .json::<Detail>()
            .points;
        let mut expected = filtered;
        expected.push(later);
        assert_eq!(stored, expected, "{name}");
        for level in 0..4 {
            let t: Tracks = hub
                .get(&format!("/v1/tracks?period=day&at={DAY}&level={level}"))
                .await
                .json();
            let lines: usize = t
                .features
                .iter()
                .map(|f| f.geometry.coordinates.len())
                .sum();
            assert_eq!(lines, case.lines, "{name}: level {level}");
            assert_no_line_enters(&t, &case.zones[0], name);
            assert_no_join_across_breaks(&t, &stored, name);
        }
    }
}

/// The line check refuses a reply whose lines and descriptions do not pair up, so no line goes
/// unchecked.
#[test]
fn line_checks_need_one_description_per_line() {
    // Two stretches of two points, 700 s apart.
    let points: Vec<Point> = [0i64, 20, 720, 740]
        .iter()
        .enumerate()
        .map(|(i, &secs)| phone_point(T0 + secs * 1000, LAT, LON + i as f64 * 0.001))
        .collect();
    let refusal = |lines: &[[usize; 2]], described: usize| -> Option<String> {
        let tracks = Tracks {
            kind: "FeatureCollection".into(),
            period: "day".into(),
            at: Some(DAY.into()),
            level: 0,
            features: vec![Feature {
                kind: "Feature".into(),
                geometry: Geometry {
                    kind: "MultiLineString".into(),
                    coordinates: lines
                        .iter()
                        .map(|l| l.iter().map(|&i| [points[i].lon, points[i].lat]).collect())
                        .collect(),
                },
                properties: Properties {
                    date: DAY.into(),
                    lines: (0..described)
                        .map(|_| LineProps {
                            source: "phone".into(),
                            mean_speed_mps: None,
                            visits: 1,
                        })
                        .collect(),
                },
            }],
            cursor: None,
        };
        std::panic::catch_unwind(|| assert_no_join_across_breaks(&tracks, &points, "made up"))
            .err()
            .map(|e| *e.downcast::<String>().expect("a formatted message"))
    };
    let paired = [[0, 1], [2, 3]];
    assert_eq!(refusal(&paired, 2), None);
    // A missing description, a surplus one, and an extra line across the gap with none.
    for (lines, described) in [
        (&paired[..], 1),
        (&paired[..], 3),
        (&[[0, 1], [2, 3], [1, 2]][..], 2),
    ] {
        let message = refusal(lines, described).expect("accepted");
        assert!(message.contains("differ in number"), "{message}");
    }
    // Described, the line across the gap is refused for what it joins.
    let message = refusal(&[[1, 2]], 1).expect("accepted");
    assert!(message.contains("joins across a gap"), "{message}");
}
