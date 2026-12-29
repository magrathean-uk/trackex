//! One paired hub on a fresh synthetic database, plain or with managed recovery, called without a
//! socket, for the tests that have to hold on both.
#![allow(dead_code)]

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use axum::Router;
use axum::body::Body;
use axum::http::{Request, StatusCode};
use hub::api::{ApiState, recovery_gate::RecoveryGate};
use hub::auth::token;
use hub::config::RecoveryConfig;
use hub::recovery::witness::Witness;
use hub::recovery::{Journal, record_hash};
use hub::store::{Store, invitations};
use rusqlite::Connection;
use tower::ServiceExt;

/// 2026-06-14T11:00:00Z, the hub's clock.
pub const NOW: i64 = 1_781_434_800_000;

pub struct Served {
    pub managed: bool,
    pub database: PathBuf,
    pub bearer: String,
    app: Router,
    dir: PathBuf,
    /// The recovery identity and generation every managed request names.
    recovery: Vec<(String, String)>,
}

pub struct Reply {
    pub status: StatusCode,
    pub body: String,
}

fn private_dir(path: &Path) {
    std::fs::create_dir_all(path).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700)).unwrap();
}

/// The deltas root holds an exact replica of every record in the working journal, from genesis.
fn assert_replicated(roots: &RecoveryConfig) {
    let bytes = std::fs::read(roots.journal.join("journal.json")).unwrap();
    let journal: Journal = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(
        journal.records.first().map(|record| record.revision),
        Some(0)
    );
    for record in &journal.records {
        let replica = roots.deltas.join("records").join(record_hash(record));
        assert_eq!(
            std::fs::read(replica).ok(),
            Some(serde_json::to_vec(record).unwrap()),
            "no replay replica of revision {}",
            record.revision
        );
    }
}

impl Served {
    /// A hub with one paired device and no background warmer. A managed one is enrolled as the
    /// command line enrols it, with its records replicated in the deltas root.
    pub async fn start(tag: &str, managed: bool) -> Self {
        Self::provision(tag, managed, true).await
    }

    /// A managed hub whose history has no genesis replica, as one enrolled without the deltas
    /// root has.
    pub async fn start_legacy(tag: &str) -> Self {
        Self::provision(tag, true, false).await
    }

    /// Where the replicas of this hub's journal records are kept.
    pub fn records(&self) -> PathBuf {
        self.dir.join("deltas").join("records")
    }

    async fn provision(tag: &str, managed: bool, replicate: bool) -> Self {
        let dir = std::env::temp_dir().canonicalize().unwrap().join(format!(
            "trackex-both-{tag}-{managed}-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let roots = RecoveryConfig {
            authority: dir.join("authority"),
            journal: dir.join("journal"),
            deltas: dir.join("deltas"),
        };
        for path in [&dir, &roots.authority, &roots.journal, &roots.deltas] {
            private_dir(path);
        }
        let database = roots.journal.join("hub.sqlite");
        drop(Store::open(&database).unwrap());
        let mut conn = Connection::open(&database).unwrap();
        if managed {
            let mut witness = Witness::lock(&roots.authority, &roots.journal, &conn).unwrap();
            if replicate {
                witness = witness.with_records(&roots.deltas).unwrap();
            }
            witness.enrol_fresh(&mut conn, true).unwrap();
            if replicate {
                assert_replicated(&roots);
            }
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
            hub::api::managed_router(state, RecoveryGate::new(database.clone(), roots))
        } else {
            hub::api::router(state)
        };
        let mut hub = Self {
            managed,
            database,
            bearer: String::new(),
            app,
            dir,
            recovery: Vec::new(),
        };
        let body = format!(r#"{{"code":"{code}","device_name":"both"}}"#);
        let request = Request::post("/v1/pair")
            .header("Trackex-Recovery", "1")
            .body(Body::from(body))
            .unwrap();
        let response = hub.app.clone().oneshot(request).await.unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        if managed {
            for name in ["Trackex-Recovery-Id", "Trackex-Restore-Generation"] {
                let value = response.headers()[name].to_str().unwrap().to_owned();
                hub.recovery.push((name.to_owned(), value));
            }
        }
        let bytes = axum::body::to_bytes(response.into_body(), 1 << 20)
            .await
            .unwrap();
        let reply: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        hub.bearer = reply["token"].as_str().unwrap().to_owned();
        hub
    }

    pub fn db(&self) -> Connection {
        Connection::open(&self.database).unwrap()
    }

    /// One request with `authorization` as sent (none: no header) and `extra` headers.
    pub async fn send(
        &self,
        method: &str,
        path: &str,
        authorization: Option<&str>,
        extra: &[(&str, &str)],
        body: &str,
    ) -> Reply {
        let mut request = Request::builder()
            .method(method)
            .uri(path)
            .header("Trackex-Recovery", "1");
        if let Some(value) = authorization {
            request = request.header("Authorization", value);
        }
        for (name, value) in &self.recovery {
            request = request.header(name, value);
        }
        for (name, value) in extra {
            request = request.header(*name, *value);
        }
        let request = request.body(Body::from(body.to_owned())).unwrap();
        let response = self.app.clone().oneshot(request).await.unwrap();
        let status = response.status();
        let bytes = axum::body::to_bytes(response.into_body(), 1 << 24)
            .await
            .unwrap();
        Reply {
            status,
            body: String::from_utf8_lossy(&bytes).into_owned(),
        }
    }

    /// [`Served::send`] with the paired device's bearer.
    pub async fn call(
        &self,
        method: &str,
        path: &str,
        extra: &[(&str, &str)],
        body: &str,
    ) -> Reply {
        let bearer = format!("Bearer {}", self.bearer);
        self.send(method, path, Some(&bearer), extra, body).await
    }
}

impl Drop for Served {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}
