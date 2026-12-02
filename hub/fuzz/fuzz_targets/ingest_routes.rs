//! Both ingest routes end to end through the router, including the private Watch privacy-gap
//! decoder of `POST /v1/ingest/watch-gaps`: any body answers 200 or an agreed 400, never a 5xx.
//! The first byte picks the route. One temp-dir hub per fuzzing process.
#![no_main]

use std::sync::{Arc, LazyLock};

use axum::body::Body;
use axum::http::Request;
use hub::api::ApiState;
use hub::api::ingest::WATCH_GAPS_PATH;
use hub::auth::token;
use hub::store::{Store, invitations};
use libfuzzer_sys::fuzz_target;
use tower::ServiceExt;

const NOW: i64 = 1_781_434_800_000;

struct Hub {
    runtime: tokio::runtime::Runtime,
    app: axum::Router,
    bearer: String,
}

async fn post(
    app: &axum::Router,
    path: &str,
    bearer: Option<&str>,
    body: Vec<u8>,
) -> (u16, Vec<u8>) {
    let mut request = Request::builder().method("POST").uri(path);
    if let Some(b) = bearer {
        request = request.header("Authorization", format!("Bearer {b}"));
    }
    let response = app
        .clone()
        .oneshot(request.body(Body::from(body)).unwrap())
        .await
        .unwrap();
    let status = response.status().as_u16();
    let bytes = axum::body::to_bytes(response.into_body(), 1 << 20)
        .await
        .unwrap();
    (status, bytes.to_vec())
}

static HUB: LazyLock<Hub> = LazyLock::new(|| {
    let dir = std::env::temp_dir().join(format!("trackex-fuzz-routes-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let db = dir.join("hub.sqlite");
    drop(Store::open(&db).unwrap());
    let code = token::new_secret();
    invitations::insert_invitation(
        &rusqlite::Connection::open(&db).unwrap(),
        &token::sha256(code.as_bytes()),
        NOW,
        NOW + 3_600_000,
    )
    .unwrap();
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let app = hub::api::router(ApiState::with_clock(db, Arc::new(|| NOW)));
    let body = format!(r#"{{"code":"{code}","device_name":"fuzz"}}"#).into_bytes();
    let (status, reply) = runtime.block_on(post(&app, "/v1/pair", None, body));
    assert_eq!(status, 200);
    let reply: serde_json::Value = serde_json::from_slice(&reply).unwrap();
    let bearer = reply["token"].as_str().unwrap().to_owned();
    Hub {
        runtime,
        app,
        bearer,
    }
});

fuzz_target!(|data: &[u8]| {
    let Some((&route, body)) = data.split_first() else {
        return;
    };
    let path = if route & 1 == 1 {
        WATCH_GAPS_PATH
    } else {
        "/v1/ingest/overland"
    };
    let hub = &*HUB;
    let (status, reply) =
        hub.runtime
            .block_on(post(&hub.app, path, Some(&hub.bearer), body.to_vec()));
    let reply: serde_json::Value = serde_json::from_slice(&reply).unwrap_or_default();
    match status {
        200 => assert_eq!(reply["result"], "ok"),
        400 => assert!(
            matches!(
                reply["error"]["code"].as_str(),
                Some("invalid_body" | "too_many_features")
            ),
            "{reply}"
        ),
        other => panic!("{path} answered {other}: {reply}"),
    }
});
