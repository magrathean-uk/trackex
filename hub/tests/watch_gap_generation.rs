//! A day detail cursor survives a Watch privacy gap that changes no break flag, and is refused
//! after one that does, also when the point it breaks is on a later page. Synthetic history only.

use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use hub::api::ApiState;
use hub::api::history::POINTS_PER_PAGE;
use hub::api::ingest::{MAX_FEATURES, WATCH_GAPS_PATH};
use hub::auth::{iso_utc_ms, token};
use hub::store::{Store, invitations};
use rusqlite::Connection;
use serde_json::{Value, json};
use tower::ServiceExt;

/// 2026-06-14T00:00:00Z, the first fix.
const T0: i64 = 1_781_395_200_000;
/// The hub clock, after every fix.
const NOW: i64 = T0 + 86_400_000;
const DAY: &str = "/v1/days/2026-06-14";

async fn send(app: &axum::Router, path: &str, bearer: &str, body: Value) -> (StatusCode, Value) {
    let post = !body.is_null();
    let mut request = Request::builder()
        .method(if post { "POST" } else { "GET" })
        .uri(path)
        .header("Content-Type", "application/json")
        .header("Trackex-Recovery", "1");
    // Pairing has no bearer yet.
    if !bearer.is_empty() {
        request = request.header("Authorization", format!("Bearer {bearer}"));
    }
    let request = request
        .body(if post {
            Body::from(body.to_string())
        } else {
            Body::empty()
        })
        .unwrap();
    let response = app.clone().oneshot(request).await.unwrap();
    let status = response.status();
    let bytes = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    (status, serde_json::from_slice(&bytes).unwrap())
}

/// A Watch fix `second` seconds after [`T0`].
fn watch(second: usize) -> Value {
    json!({
        "type": "Feature",
        "geometry": {"type": "Point", "coordinates": [10.0, 50.0]},
        "properties": {
            "timestamp": iso_utc_ms(T0 + second as i64 * 1_000),
            "device_id": "watch-a",
            "trackex_source": "watch"
        }
    })
}

/// The `break_before` of every point of a day detail page.
fn breaks(page: &Value) -> Vec<bool> {
    let points = page["points"].as_array().unwrap();
    points
        .iter()
        .map(|p| p["break_before"].as_bool().unwrap())
        .collect()
}

#[tokio::test]
async fn only_a_gap_that_changes_a_flag_ends_a_day_cursor() {
    let dir = std::env::temp_dir().join(format!("trackex-gap-cursor-{}", token::new_uuid()));
    std::fs::create_dir_all(&dir).unwrap();
    let database = dir.join("history.sqlite");
    drop(Store::open(&database).unwrap());
    let code = token::new_secret();
    let conn = Connection::open(&database).unwrap();
    invitations::insert_invitation(&conn, &token::sha256(code.as_bytes()), NOW, NOW + 3_600_000)
        .unwrap();
    drop(conn);
    let state = ApiState::with_clock(database.clone(), Arc::new(|| NOW));
    let app = hub::cli::app_with(state, database.clone());
    let pair = json!({"code": code, "device_name": "synthetic"});
    let (status, reply) = send(&app, "/v1/pair", "", pair).await;
    assert_eq!(status, StatusCode::OK, "{reply}");
    let bearer = reply["token"].as_str().unwrap().to_owned();

    // One point more than a page.
    let last = POINTS_PER_PAGE;
    let seconds: Vec<usize> = (0..=last).collect();
    for chunk in seconds.chunks(MAX_FEATURES) {
        let locations: Vec<Value> = chunk.iter().map(|&s| watch(s)).collect();
        let body = json!({"locations": locations});
        let (status, reply) = send(&app, "/v1/ingest/overland", &bearer, body).await;
        assert_eq!(status, StatusCode::OK, "{reply}");
    }
    // A gap `after_ms` after `T0`, carried by the last fix.
    let gap = async |after_ms: i64| {
        let body = json!({
            "locations": [watch(last)],
            "watch_privacy_gaps": [{"device_id": "watch-a", "after_ms": T0 + after_ms}]
        });
        let (status, reply) = send(&app, WATCH_GAPS_PATH, &bearer, body).await;
        assert_eq!(status, StatusCode::OK, "{reply}");
    };
    let get = async |path: String| send(&app, &path, &bearer, Value::Null).await;

    gap(10_500).await;
    let (_, first) = get(DAY.into()).await;
    let cursor = first["cursor"].as_str().unwrap().to_owned();
    let next = format!("{DAY}?cursor={cursor}");
    let (status, second) = get(next.clone()).await;
    assert_eq!(status, StatusCode::OK, "{second}");
    assert_eq!(breaks(&second), [false]);

    // Next to the first gap, and at the time of the fix before it: the same fix stays broken.
    for redundant in [10_700, 10_000] {
        gap(redundant).await;
        assert_eq!(get(next.clone()).await, (StatusCode::OK, second.clone()));
        assert_eq!(get(DAY.into()).await.1, first);
    }

    // Before the only point of the second page.
    gap(last as i64 * 1_000 - 500).await;
    let (status, refused) = get(next).await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(refused["error"]["code"], "invalid_cursor", "{refused}");
    let (_, renewed) = get(DAY.into()).await;
    let cursor = renewed["cursor"].as_str().unwrap();
    let (_, moved) = get(format!("{DAY}?cursor={cursor}")).await;
    assert_eq!(breaks(&moved), [true]);
    std::fs::remove_dir_all(&dir).unwrap();
}
