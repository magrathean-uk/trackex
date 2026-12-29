//! Migration 23: what was built under the wide purged runs migration 18 split is built again, so
//! an upgraded hub serves the same days, tracks and tiles with and without caches. Synthetic
//! coordinates only.

#[path = "support/synth.rs"]
mod synth;

use hub::geo::tiles::normalised;
use hub::recovery::logical_digest;
use hub::store::migrations::{self, LATEST, MIGRATIONS};
use rusqlite::{Connection, params};
use synth::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

const DEVICE: &str = "synthetic-phone";
const DAY_MS: i64 = 86_400_000;
const HOUR_MS: i64 = 3_600_000;
const LAT: f64 = 47.5;
const LON: f64 = 19.0;
const ZOOM: u8 = 12;
/// The version of migration 23.
const REPAIR: u32 = 23;

/// Days before `T0`'s day with a walk: three inside the wide run, two outside it.
const INSIDE: [i64; 3] = [4, 3, 2];
const OUTSIDE: [i64; 2] = [9, 0];

/// Ten points a minute apart from 11:00 UTC, `back` days before 14 June 2026.
fn walk(back: i64) -> Vec<Point> {
    (0..10)
        .map(|i| {
            let lat = LAT + back as f64 * 0.0005;
            phone_point(T0 - back * DAY_MS + i * 60_000, lat, LON + i as f64 * 0.001)
        })
        .collect()
}

/// Walks on five days, and what a purge by an earlier build left: two deletion keys two days apart
/// and one run from the first to the last, over every walk of [`INSIDE`].
fn history(hub: &Hub) {
    let mut db = hub.db();
    for back in INSIDE.into_iter().chain(OUTSIDE) {
        insert_direct(&mut db, &walk(back), DEVICE);
    }
    let first = T0 - INSIDE[0] * DAY_MS - HOUR_MS;
    let last = T0 - INSIDE[2] * DAY_MS + HOUR_MS;
    for ts in [first, last] {
        db.execute(
            "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES (?1, ?2, 'phone')",
            params![DEVICE, ts],
        )
        .unwrap();
    }
    db.execute(
        "INSERT INTO purged_run (device_id, from_ms, to_ms) VALUES (?1, ?2, ?3)",
        params![DEVICE, first, last],
    )
    .unwrap();
}

/// Leaves the database as a hub at schema `version` held it, with whatever is cached now.
fn rewind(hub: &Hub, version: u32) {
    let db = hub.db();
    if version >= 18 {
        // Migration 18 as an earlier upgrade ran it: the runs are split, the caches are not.
        db.execute_batch(MIGRATIONS[17]).unwrap();
    }
    if version < 19 {
        db.execute_batch("DROP INDEX purged_run_by_from").unwrap();
    }
    if version < 20 {
        db.execute_batch("DROP TRIGGER store_mark_deleted_keys_insert; DROP TABLE store_mark;")
            .unwrap();
    }
    if version < 22 {
        db.execute_batch("DROP TABLE rotation_retry").unwrap();
    }
    db.pragma_update(None, "user_version", version).unwrap();
}

async fn get_bytes(hub: &Hub, path: &str) -> Vec<u8> {
    let mut stream = TcpStream::connect(hub.addr).await.unwrap();
    let head = format!(
        "GET {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\
         Authorization: Bearer {}\r\n\r\n",
        hub.bearer
    );
    stream.write_all(head.as_bytes()).await.unwrap();
    let mut raw = Vec::new();
    stream.read_to_end(&mut raw).await.unwrap();
    assert!(raw.starts_with(b"HTTP/1.1 200"), "{path}");
    let split = raw.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
    raw.split_off(split + 4)
}

#[derive(Debug, PartialEq)]
struct Served {
    days: String,
    tracks: Vec<String>,
    tile: Vec<u8>,
}

/// Days, tracks at every level and one tile over all the walks, as a warm hub serves them.
async fn served(hub: &Hub) -> Served {
    hub.warm();
    let days = hub.get("/v1/days?from=2026-06-01&to=2026-06-30").await;
    assert_eq!(days.status, 200, "{}", days.body);
    let mut tracks = Vec::new();
    for level in 0..4 {
        let reply = hub
            .get(&format!("/v1/tracks?period=all&level={level}"))
            .await;
        assert_eq!(reply.status, 200, "{}", reply.body);
        tracks.push(reply.body);
    }
    let (nx, ny) = normalised(LAT, LON).unwrap();
    let n = f64::from(1u32 << ZOOM);
    let (x, y) = ((nx * n) as u32, (ny * n) as u32);
    Served {
        days: days.body,
        tracks,
        tile: get_bytes(hub, &format!("/v1/tiles/{ZOOM}/{x}/{y}")).await,
    }
}

fn migrate_to(hub: &Hub, version: u32) {
    migrations::migrate_to(&mut hub.db(), version).unwrap();
}

fn generations(conn: &Connection) -> Vec<(String, i64)> {
    conn.prepare("SELECT day, generation FROM day_index ORDER BY day")
        .unwrap()
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .unwrap()
        .collect::<rusqlite::Result<_>>()
        .unwrap()
}

fn count(conn: &Connection, table: &str) -> i64 {
    conn.query_row(&format!("SELECT count(*) FROM {table}"), [], |r| r.get(0))
        .unwrap()
}

#[tokio::test]
async fn cached_and_uncached_upgrades_serve_the_same_history() {
    for from in [17, 18, 20, 22] {
        // Nothing is read before this upgrade, so nothing is cached: the reference.
        let cold = Hub::start(&format!("repair-cold-{from}")).await;
        history(&cold);
        rewind(&cold, from);
        migrate_to(&cold, LATEST);
        let expected = served(&cold).await;

        let hub = Hub::start(&format!("repair-warm-{from}")).await;
        history(&hub);
        served(&hub).await;
        for table in ["day_summary", "day_geometry", "day_line_boxes", "tiles"] {
            assert!(count(&hub.db(), table) > 0, "{from}: {table} is cached");
        }
        rewind(&hub, from);

        // Without migration 23 all three are stale.
        migrate_to(&hub, REPAIR - 1);
        let stale = served(&hub).await;
        assert_ne!(stale.days, expected.days, "{from}");
        assert_ne!(stale.tracks, expected.tracks, "{from}");
        assert_ne!(stale.tile, expected.tile, "{from}");
        let digest = logical_digest(&hub.db()).unwrap();
        let before = generations(&hub.db());

        migrate_to(&hub, LATEST);
        assert_eq!(logical_digest(&hub.db()).unwrap(), digest, "{from}");
        // Oldest first: 5 June, the three days inside the run, then 14 June.
        let moved: Vec<i64> = generations(&hub.db())
            .iter()
            .zip(&before)
            .map(|(after, before)| after.1 - before.1)
            .collect();
        assert_eq!(moved, [0, 1, 1, 1, 0], "{from}");
        assert_eq!(served(&hub).await, expected, "{from}");

        // A rerun of the statements builds the same days again.
        hub.db().execute_batch(MIGRATIONS[22]).unwrap();
        assert_eq!(served(&hub).await, expected, "{from}: rerun");
        assert_eq!(logical_digest(&hub.db()).unwrap(), digest, "{from}: rerun");
    }
}

#[tokio::test]
async fn an_interrupted_repair_rolls_back_and_succeeds_on_retry() {
    let cold = Hub::start("repair-retry-cold").await;
    history(&cold);
    rewind(&cold, 22);
    migrate_to(&cold, LATEST);
    let expected = served(&cold).await;

    let hub = Hub::start("repair-retry").await;
    history(&hub);
    served(&hub).await;
    rewind(&hub, 22);
    let stale = served(&hub).await;
    let state = |conn: &Connection| {
        (
            migrations::version(conn).unwrap(),
            generations(conn),
            ["day_summary", "day_geometry", "day_line_boxes"].map(|t| count(conn, t)),
        )
    };
    let before = state(&hub.db());

    // A stop before the commit.
    let mut db = hub.db();
    let tx = db.transaction().unwrap();
    tx.execute_batch(MIGRATIONS[22]).unwrap();
    drop(tx);
    assert_eq!(state(&db), before);

    // A failure at the last delete, after the generations and the other caches changed.
    db.execute_batch(
        "CREATE TEMP TRIGGER fail_repair BEFORE DELETE ON main.day_geometry
         BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END;",
    )
    .unwrap();
    let error = migrations::migrate_to(&mut db, LATEST).unwrap_err();
    assert!(error.to_string().contains("synthetic failure"), "{error}");
    assert_eq!(state(&db), before);
    assert_eq!(served(&hub).await, stale);

    db.execute_batch("DROP TRIGGER temp.fail_repair").unwrap();
    migrations::migrate_to(&mut db, LATEST).unwrap();
    assert_eq!(migrations::version(&db).unwrap(), LATEST);
    assert_eq!(served(&hub).await, expected);
}

#[test]
fn the_repair_takes_days_within_600_seconds_of_an_installs_deletion_keys() {
    let mut conn = Connection::open_in_memory().unwrap();
    migrations::migrate_to(&mut conn, REPAIR - 1).unwrap();
    let first = T0 - 5 * DAY_MS;
    let last = T0;
    // One point a day: 600 s and 601 s before the first key and after the last, and one of
    // another install between them.
    for (device, ts) in [
        ("a", first - 600_000),
        ("a", first - DAY_MS - 601_000),
        ("b", first + 2 * DAY_MS),
        ("a", last + 600_000),
        ("a", last + DAY_MS + 601_000),
    ] {
        insert_direct(&mut conn, &[phone_point(ts, LAT, LON)], device);
    }
    for ts in [first, last] {
        conn.execute(
            "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES ('a', ?1, 'phone')",
            [ts],
        )
        .unwrap();
    }
    let before = generations(&conn);
    assert_eq!(before.len(), 5);

    // Deletion keys alone (a day deletion) leave every day as it is.
    conn.execute_batch(MIGRATIONS[22]).unwrap();
    assert_eq!(generations(&conn), before);

    conn.execute(
        "INSERT INTO purged_run (device_id, from_ms, to_ms) VALUES ('a', ?1, ?1)",
        [first],
    )
    .unwrap();
    migrations::migrate_to(&mut conn, LATEST).unwrap();
    let moved: Vec<i64> = generations(&conn)
        .iter()
        .zip(&before)
        .map(|(after, before)| after.1 - before.1)
        .collect();
    assert_eq!(moved, [0, 1, 1, 1, 0]);
}
