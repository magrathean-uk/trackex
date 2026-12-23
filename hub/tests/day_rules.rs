//! Interface 3 rules 1 to 3 at their limits: the hub's replies for the rules day in
//! `fixtures/history/`, which the phone's tests and `tools/contract` read too, and migration 21,
//! which rebuilds the days whose lines a position jump used to join.

#[path = "support/synth.rs"]
mod synth;

use hub::store::migrations;
use rusqlite::{Connection, params};
use synth::*;

const DAY: &str = "2026-06-15";

fn fixture<T: for<'de> serde::Deserialize<'de>>(name: &str) -> T {
    axum::Json::<T>::from_bytes(history_fixture(name).as_bytes())
        .unwrap()
        .0
}

/// The features of an `overland-batch` fixture, as one piece of its `locations` array.
fn batch_features(name: &str) -> String {
    let body = history_fixture(name);
    let (from, to) = (body.find('[').unwrap() + 1, body.rfind(']').unwrap());
    body[from..to].to_owned()
}

#[tokio::test]
async fn the_rules_day_reads_back_as_the_shared_fixtures() {
    let hub = Hub::start("rules-day").await;
    hub.ingest(&[batch_features("overland-batch--rules-day.json")])
        .await;

    let detail: Detail = hub.get(&format!("/v1/days/{DAY}")).await.json();
    assert_eq!(detail, fixture::<Detail>("day-detail--rules-day.json"));

    let days: Days = hub
        .get(&format!("/v1/days?from={DAY}&to={DAY}"))
        .await
        .json();
    let want: Days = fixture("days--rules-day.json");
    assert_eq!(days.days.len(), 1);
    let (got, want) = (&days.days[0], &want.days[0]);
    assert!(
        (got.distance_m - want.distance_m).abs() <= 0.1,
        "{} is not {}",
        got.distance_m,
        want.distance_m
    );
    assert_eq!(
        (got.duration_s, got.max_speed_mps, got.point_count),
        (want.duration_s, want.max_speed_mps, want.point_count)
    );

    let tracks: Tracks = hub
        .get(&format!("/v1/tracks?period=day&at={DAY}&level=0"))
        .await
        .json();
    assert_eq!(tracks, fixture::<Tracks>("tracks--rules-day-level0.json"));
}

/// 2026-06-14T00:00:00Z.
const D14: i64 = 1_781_395_200_000;
const DAY_MS: i64 = 86_400_000;

/// A phone fix on the day `day` days after 2026-06-14, `s` seconds after its midnight.
fn add(conn: &Connection, day: i64, s: i64, lat: f64, lon: f64, event: Option<&str>) {
    let ts_ms = D14 + day * DAY_MS + s * 1000;
    conn.execute(
        "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon, altitude,
             horizontal_accuracy, speed, course, source, event, synthetic, break_before, keep)
         VALUES ('d', ?1, 0, ?2, ?3, ?4, NULL, 5.0, 1.0, -1.0, 'phone', ?5, 0, 0, 0)",
        params![
            ts_ms,
            hub::store::points::day_key(ts_ms, 0),
            lat,
            lon,
            event
        ],
    )
    .unwrap();
}

fn column<T: rusqlite::types::FromSql>(conn: &Connection, sql: &str) -> Vec<T> {
    let mut stmt = conn.prepare(sql).unwrap();
    stmt.query_map([], |r| r.get(0))
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

#[test]
fn migration_21_rebuilds_only_the_days_that_hold_a_position_jump() {
    let mut conn = Connection::open_in_memory().unwrap();
    migrations::migrate_to(&mut conn, 20).unwrap();
    for k in 0..5 {
        let east = 10.0 + k as f64 * 1e-4;
        // The 14th: a walk whose third fix lies 50 km north. The 15th: the walk alone.
        add(
            &conn,
            0,
            k * 10,
            if k == 2 { 50.45 } else { 50.0 },
            east,
            None,
        );
        add(&conn, 1, k * 10, 50.0, east, None);
        // The 16th: a walk across the antimeridian, a few metres a step and no jump.
        let over = 179.9998 + k as f64 * 1e-4;
        let over = if over > 180.0 { over - 360.0 } else { over };
        add(&conn, 2, k * 10, 0.0, over, None);
        // The 17th: a visit placed 50 km off. It is no part of a line, so nothing changes.
        let visit = (k == 2).then_some("arrived");
        let lat = if k == 2 { 50.45 } else { 50.0 };
        add(&conn, 3, k * 10, lat, east, visit);
    }
    conn.execute_batch(
        "INSERT INTO day_geometry (day, level, geojson, vertex_count)
             SELECT day, 0, '{}', 0 FROM day_index;
         INSERT INTO day_line_boxes (day, level, boxes) SELECT day, 0, x'00' FROM day_index;",
    )
    .unwrap();
    let generations = "SELECT generation FROM day_index ORDER BY day";
    let before: Vec<i64> = column(&conn, generations);
    assert_eq!(before.len(), 4);

    migrations::migrate_to(&mut conn, 21).unwrap();
    let after: Vec<i64> = column(&conn, generations);
    assert_eq!(after[0], before[0] + 1, "the day with the jump is stale");
    assert_eq!(after[1..], before[1..], "the other days are untouched");
    for table in ["day_geometry", "day_line_boxes"] {
        let kept: Vec<String> = column(&conn, &format!("SELECT day FROM {table} ORDER BY day"));
        assert_eq!(kept, ["2026-06-15", "2026-06-16", "2026-06-17"], "{table}");
    }
    assert_eq!(column::<i64>(&conn, "SELECT count(*) FROM points"), [20]);

    // Rerunning it, as an interrupted upgrade may, only marks the same day once more.
    conn.execute_batch(migrations::MIGRATIONS[20]).unwrap();
    let again: Vec<i64> = column(&conn, generations);
    assert_eq!(again[0], after[0] + 1);
    assert_eq!(again[1..], after[1..]);
}
