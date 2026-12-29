//! Both ingest routes on a plain hub (which records no recovery delta) and on a managed hub
//! (which does) store the same rows, also for repeated uploads, and renew the successor day of a
//! Watch privacy gap only when its break moves. Synthetic history only.
#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use hub::api::ingest::WATCH_GAPS_PATH;
use hub::api::{ApiState, recovery_gate::RecoveryGate};
use hub::auth::token;
use hub::config::RecoveryConfig;
use hub::recovery::witness::Witness;
use hub::store::{Store, invitations};
use rusqlite::Connection;
use rusqlite::types::Value as Sql;
use serde_json::{Value, json};
use tower::ServiceExt;

/// 2026-06-14T11:00:00Z, the hub clock.
const NOW: i64 = 1_781_434_800_000;
/// 2026-06-14T22:00:00Z.
const T0: i64 = 1_781_474_400_000;
const OVERLAND: &str = "/v1/ingest/overland";

fn private_dir(path: &Path) {
    std::fs::create_dir_all(path).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}

struct Served {
    database: PathBuf,
    app: axum::Router,
    headers: Vec<(&'static str, String)>,
}

impl Served {
    /// A paired hub under `dir`, managed or plain.
    async fn start(dir: &Path, managed: bool) -> Self {
        private_dir(dir);
        let [authority, journal, deltas] = ["authority", "journal", "deltas"].map(|name| {
            let root = dir.join(name);
            private_dir(&root);
            root
        });
        let database = journal.join("history.sqlite");
        drop(Store::open(&database).unwrap());
        let mut conn = Connection::open(&database).unwrap();
        if managed {
            Witness::lock(&authority, &journal, &conn)
                .unwrap()
                .enrol_fresh(&mut conn, true)
                .unwrap();
        }
        let code = token::new_secret();
        invitations::insert_invitation(
            &conn,
            &token::sha256(code.as_bytes()),
            NOW,
            NOW + 3_600_000,
        )
        .unwrap();
        drop(conn);
        let state = ApiState::with_clock(database.clone(), Arc::new(|| NOW));
        let app = if managed {
            let recovery = RecoveryConfig {
                authority,
                journal,
                deltas,
            };
            hub::api::managed_router(state, RecoveryGate::new(database.clone(), recovery))
        } else {
            hub::cli::app_with(state, database.clone())
        };
        let mut served = Self {
            database,
            app,
            headers: vec![("Trackex-Recovery", "1".into())],
        };
        let body = json!({"code": code, "device_name": "synthetic"}).to_string();
        let (status, headers, reply) = served.send("/v1/pair", None, &body).await;
        assert_eq!(status, StatusCode::OK, "{reply}");
        served.headers.push((
            "Authorization",
            format!("Bearer {}", reply["token"].as_str().unwrap()),
        ));
        if managed {
            for name in ["Trackex-Recovery-Id", "Trackex-Restore-Generation"] {
                let value = headers[name].to_str().unwrap().to_owned();
                served.headers.push((name, value));
            }
        }
        served
    }

    async fn send(
        &self,
        path: &str,
        operation: Option<&str>,
        body: &str,
    ) -> (StatusCode, axum::http::HeaderMap, Value) {
        let mut request = Request::builder()
            .method("POST")
            .uri(path)
            .header("Content-Type", "application/json");
        for (name, value) in &self.headers {
            request = request.header(*name, value);
        }
        if let Some(operation) = operation {
            request = request.header("Trackex-Operation-Id", operation);
        }
        let request = request.body(Body::from(body.to_owned())).unwrap();
        let response = self.app.clone().oneshot(request).await.unwrap();
        let (parts, body) = response.into_parts();
        let bytes = axum::body::to_bytes(body, 1_048_576).await.unwrap();
        let json = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
        (parts.status, parts.headers, json)
    }

    fn rows(&self) -> Vec<Vec<Sql>> {
        let conn = Connection::open(&self.database).unwrap();
        let mut rows = Vec::new();
        for sql in [
            "SELECT * FROM points ORDER BY device_id, ts_ms, source",
            "SELECT * FROM watch_privacy_gap ORDER BY device_id, t_ms",
            "SELECT day, point_count, generation FROM day_index ORDER BY day",
        ] {
            let mut stmt = conn.prepare(sql).unwrap();
            let columns = stmt.column_count();
            let found = stmt
                .query_map([], |row| (0..columns).map(|i| row.get(i)).collect())
                .unwrap();
            rows.extend(found.map(Result::unwrap));
        }
        rows
    }

    /// The generation of the successors' day.
    fn generation(&self) -> i64 {
        Connection::open(&self.database)
            .unwrap()
            .query_row(
                "SELECT generation FROM day_index WHERE day = '2026-06-15'",
                [],
                |row| row.get(0),
            )
            .unwrap()
    }
}

fn feature(install: &str, time: &str, source: &str, broken: bool) -> Value {
    json!({
        "type": "Feature",
        "geometry": {"type": "Point", "coordinates": [10.0, 50.0]},
        "properties": {
            "timestamp": time, "device_id": install,
            "trackex_source": source, "trackex_break": broken
        }
    })
}

/// A fix at 22:00:`second`Z, on the 14th.
fn watch(install: &str, second: u32) -> Value {
    let time = format!("2026-06-14T22:00:{second:02}Z");
    feature(install, &time, "watch", false)
}

/// Fixes at 22:00:20Z and, on the 15th, 22:01:40Z, with a gap at 22:00:10Z.
fn gap_upload(install: &str) -> String {
    json!({
        "locations": [
            watch(install, 20),
            feature(install, "2026-06-15T12:01:40+14:00", "watch", false),
            feature("phone-a", "2026-06-14T22:00:05Z", "phone", false),
        ],
        "watch_privacy_gaps": [{"device_id": install, "after_ms": T0 + 10_000}]
    })
    .to_string()
}

#[tokio::test]
async fn plain_and_managed_routes_store_the_same_rows_and_generations() {
    let dir = std::env::temp_dir()
        .canonicalize()
        .unwrap()
        .join(format!("trackex-ingest-capture-{}", token::new_uuid()));
    private_dir(&dir);
    let plain = Served::start(&dir.join("plain"), false).await;
    let managed = Served::start(&dir.join("managed"), true).await;

    let broken = feature("phone-a", "2026-06-14T22:00:05Z", "phone", true);
    // Path, body and whether the 15th, once it exists, gets a new generation.
    let steps = [
        (WATCH_GAPS_PATH, gap_upload("watch-a"), true),
        // A later fix than the gap's consumer, with a break for a stored point.
        (
            OVERLAND,
            json!({"locations": [watch("watch-a", 50), broken]}).to_string(),
            false,
        ),
        // Takes the break over from a successor on the 14th.
        (
            OVERLAND,
            json!({"locations": [watch("watch-a", 15)]}).to_string(),
            false,
        ),
        (
            WATCH_GAPS_PATH,
            json!({
                "locations": [
                    watch("watch-b", 0),
                    feature("watch-b", "2026-06-15T12:01:40+14:00", "watch", false),
                ],
                "watch_privacy_gaps": [{"device_id": "watch-b", "after_ms": T0 + 10_000}]
            })
            .to_string(),
            true,
        ),
        // Takes the break over from the successor on the 15th.
        (
            OVERLAND,
            json!({"locations": [watch("watch-b", 50)]}).to_string(),
            true,
        ),
    ];
    for (i, (path, body, moves)) in steps.iter().enumerate() {
        let before = (i > 0).then(|| (plain.generation(), managed.generation()));
        let operation = format!("input-{i}");
        let (status, _, reply) = plain.send(path, None, body).await;
        assert_eq!(status, StatusCode::OK, "{i}: {reply}");
        let (status, _, first) = managed.send(path, Some(&operation), body).await;
        assert_eq!(status, StatusCode::OK, "{i}: {first}");
        assert_eq!(plain.rows(), managed.rows(), "{i}");
        if let Some((was_plain, was_managed)) = before {
            assert_eq!(plain.generation() != was_plain, *moves, "plain {i}");
            assert_eq!(managed.generation() != was_managed, *moves, "managed {i}");
        }

        let stored = plain.rows();
        assert_eq!(plain.send(path, None, body).await.0, StatusCode::OK);
        let (status, _, again) = managed.send(path, Some(&operation), body).await;
        assert_eq!((status, again), (StatusCode::OK, first), "{i}");
        assert_eq!(plain.rows(), stored, "{i}: repeated");
        assert_eq!(managed.rows(), stored, "{i}: replayed");
    }
    std::fs::remove_dir_all(&dir).unwrap();
}
