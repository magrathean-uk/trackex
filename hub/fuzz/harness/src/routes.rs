//! Both ingest routes end to end through the router, including the private Watch privacy-gap
//! decoder of `POST /v1/ingest/watch-gaps`: a body up to [`BODY_LIMIT`] bytes answers 200 or an
//! agreed 400, a longer one 413 `payload_too_large`, and neither ever a 5xx.
//! The first byte picks the route. One temp-dir hub is kept for [`HUB_LIFETIME`] inputs and then
//! rebuilt from scratch, so the SQLite file cannot grow without bound over a long run.

use std::sync::{Arc, Mutex};

use axum::body::Body;
use axum::http::Request;
use hub::api::ApiState;
use hub::api::ingest::{BODY_LIMIT, WATCH_GAPS_PATH};
use hub::auth::token;
use hub::store::{Store, invitations};
use tower::ServiceExt;

const NOW: i64 = 1_781_434_800_000;

/// Inputs served by one hub before it is thrown away.
pub const HUB_LIFETIME: u32 = 5_000;

struct Hub {
    runtime: tokio::runtime::Runtime,
    app: axum::Router,
    bearer: String,
    dir: std::path::PathBuf,
    served: u32,
}

impl Drop for Hub {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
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

fn new_hub() -> Hub {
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
        dir,
        served: 0,
    }
}

/// The code of a reply that is exactly `{"error":{"code","message"}}`.
fn error_code(reply: &serde_json::Value) -> Option<&str> {
    let envelope = reply.as_object().filter(|o| o.len() == 1)?;
    let error = envelope
        .get("error")?
        .as_object()
        .filter(|o| o.len() == 2)?;
    error.get("message")?.as_str()?;
    error.get("code")?.as_str()
}

/// Panics unless the reply is one an ingest route documents for a body of `body_len` bytes.
fn check_reply(path: &str, body_len: usize, status: u16, reply: &[u8]) {
    let reply: serde_json::Value = serde_json::from_slice(reply).unwrap_or_default();
    let expected = match (body_len > BODY_LIMIT, status) {
        (false, 200) => reply["result"] == "ok",
        (false, 400) => matches!(
            error_code(&reply),
            Some("invalid_body" | "too_many_features")
        ),
        (true, 413) => error_code(&reply) == Some("payload_too_large"),
        _ => false,
    };
    assert!(
        expected,
        "{path} answered {status} to {body_len} bytes: {reply}"
    );
}

static HUB: Mutex<Option<Hub>> = Mutex::new(None);

pub fn ingest_routes(data: &[u8]) {
    let Some((&route, body)) = data.split_first() else {
        return;
    };
    let path = if route & 1 == 1 {
        WATCH_GAPS_PATH
    } else {
        "/v1/ingest/overland"
    };
    let mut slot = HUB.lock().unwrap_or_else(|e| e.into_inner());
    if slot.as_ref().is_none_or(|h| h.served >= HUB_LIFETIME) {
        *slot = None; // drop the old one first: it owns the directory the new one recreates
        *slot = Some(new_hub());
    }
    let hub = slot.as_mut().unwrap();
    hub.served += 1;
    let (status, reply) =
        hub.runtime
            .block_on(post(&hub.app, path, Some(&hub.bearer), body.to_vec()));
    check_reply(path, body.len(), status, &reply);
}

#[cfg(test)]
mod tests {
    use super::*;

    const PATH: &str = "/v1/ingest/overland";
    const OK: &str = r#"{"result":"ok"}"#;

    fn refusal(code: &str) -> String {
        format!(r#"{{"error":{{"code":"{code}","message":"synthetic"}}}}"#)
    }

    fn accepts(body_len: usize, status: u16, reply: &str) -> bool {
        std::panic::catch_unwind(|| check_reply(PATH, body_len, status, reply.as_bytes())).is_ok()
    }

    #[test]
    fn only_the_documented_replies_pass_on_each_side_of_the_limit() {
        let replies = [
            (200, OK.to_owned()),
            (400, refusal("invalid_body")),
            (400, refusal("too_many_features")),
            (413, refusal("payload_too_large")),
        ];
        for (body_len, over) in [
            (BODY_LIMIT - 1, false),
            (BODY_LIMIT, false),
            (BODY_LIMIT + 1, true),
        ] {
            for (status, reply) in &replies {
                assert_eq!(
                    accepts(body_len, *status, reply),
                    (*status == 413) == over,
                    "{body_len} bytes, {status} {reply}"
                );
            }
        }
    }

    #[test]
    fn other_statuses_codes_and_envelopes_fail() {
        for body_len in [BODY_LIMIT, BODY_LIMIT + 1] {
            for status in [200, 400, 401, 408, 413, 500, 503] {
                for reply in ["", "{}", &refusal("internal")] {
                    assert!(!accepts(body_len, status, reply), "{status} {reply}");
                }
            }
        }
        for reply in [
            r#"{"error":{"code":"payload_too_large"}}"#,
            r#"{"error":{"code":"payload_too_large","message":1}}"#,
            r#"{"error":{"code":"payload_too_large","message":"m","extra":1}}"#,
            r#"{"error":{"code":"payload_too_large","message":"m"},"result":"ok"}"#,
        ] {
            assert!(!accepts(BODY_LIMIT + 1, 413, reply), "{reply}");
        }
    }

    /// Through the router, so the hub's own limit and replies are what is checked.
    #[test]
    fn both_routes_answer_as_documented_around_the_limit() {
        for route in [0_u8, 1] {
            for body_len in [BODY_LIMIT - 1, BODY_LIMIT, BODY_LIMIT + 1] {
                let mut input = vec![b' '; body_len + 1];
                input[0] = route;
                ingest_routes(&input);
            }
        }
    }
}
