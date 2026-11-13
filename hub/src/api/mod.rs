//! The `/v1/` API: shared state, the error envelope and the router.
//!
//! Every `/v1/` route except `POST /v1/pair` sits behind [`auth::require_bearer`], which answers
//! 401 `unauthorized` before the route sees the request; an unknown `/v1/` path is 404
//! `not_found` only for a valid bearer.

pub mod delete;
pub mod history;
pub mod ingest;

use std::path::PathBuf;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{SystemTime, UNIX_EPOCH};

use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router, middleware};
use serde::Serialize;

use crate::auth;
use crate::geo::visits::VisitCache;
use crate::store::{Store, StoreError};

/// Current UTC time in milliseconds; replaceable in tests.
pub type Clock = Arc<dyn Fn() -> i64 + Send + Sync>;

/// The system clock.
pub fn system_clock() -> Clock {
    Arc::new(|| {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
    })
}

/// State shared by the API handlers: the database, opened on first use, and the clock.
#[derive(Clone)]
pub struct ApiState {
    inner: Arc<Inner>,
}

struct Inner {
    database: PathBuf,
    store: Mutex<Option<Store>>,
    clock: Clock,
    visits: Arc<VisitCache>,
}

impl ApiState {
    /// State for the database at `database` with the system clock.
    pub fn new(database: PathBuf) -> Self {
        Self::with_clock(database, system_clock())
    }

    /// State with an explicit clock.
    pub fn with_clock(database: PathBuf, clock: Clock) -> Self {
        Self {
            inner: Arc::new(Inner {
                database,
                store: Mutex::new(None),
                clock,
                visits: Arc::default(),
            }),
        }
    }

    /// The current time in UTC milliseconds.
    pub fn now_ms(&self) -> i64 {
        (self.inner.clock)()
    }

    /// The `visits` index cache of the history API.
    pub fn visit_cache(&self) -> Arc<VisitCache> {
        Arc::clone(&self.inner.visits)
    }

    /// Runs `f` on the store in a blocking task, opening (and migrating) it first if needed.
    pub async fn with_store<T, F>(&self, f: F) -> Result<T, ApiError>
    where
        T: Send + 'static,
        F: FnOnce(&mut Store) -> Result<T, StoreError> + Send + 'static,
    {
        let inner = Arc::clone(&self.inner);
        tokio::task::spawn_blocking(move || {
            let mut guard = inner.store.lock().unwrap_or_else(PoisonError::into_inner);
            if guard.is_none() {
                *guard = Some(Store::open(&inner.database).map_err(ApiError::unavailable)?);
            }
            let store = guard.as_mut().expect("store opened above");
            f(store).map_err(ApiError::internal)
        })
        .await
        .map_err(|_| ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "task failed"))?
    }
}

/// A non-2xx reply with the error envelope `{"error":{"code","message"}}`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ApiError {
    pub status: StatusCode,
    pub code: &'static str,
    pub message: String,
}

impl ApiError {
    pub fn new(status: StatusCode, code: &'static str, message: impl Into<String>) -> Self {
        Self {
            status,
            code,
            message: message.into(),
        }
    }

    /// 401 `unauthorized`.
    pub fn unauthorized() -> Self {
        Self::new(
            StatusCode::UNAUTHORIZED,
            "unauthorized",
            "missing, wrong, expired or revoked bearer",
        )
    }

    /// 400 `invalid_body`.
    pub fn invalid_body(message: impl Into<String>) -> Self {
        Self::new(StatusCode::BAD_REQUEST, "invalid_body", message)
    }

    /// 500 `internal`, logging the cause on stderr.
    pub fn internal(e: StoreError) -> Self {
        eprintln!("trackex-hub: {e}");
        Self::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal",
            "internal error; retry later",
        )
    }

    /// 503 `not_ready`, logging the cause on stderr.
    pub fn unavailable(e: StoreError) -> Self {
        eprintln!("trackex-hub: {e}");
        Self::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "not_ready",
            "database unavailable; retry later",
        )
    }
}

#[derive(Serialize)]
struct Envelope<'a> {
    error: Detail<'a>,
}

#[derive(Serialize)]
struct Detail<'a> {
    code: &'a str,
    message: &'a str,
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let body = Envelope {
            error: Detail {
                code: self.code,
                message: &self.message,
            },
        };
        (self.status, Json(body)).into_response()
    }
}

async fn not_found() -> ApiError {
    ApiError::new(StatusCode::NOT_FOUND, "not_found", "unknown route")
}

/// The `/v1/` routes, with bearer authentication on all but `POST /v1/pair`.
pub fn router(state: ApiState) -> Router {
    Router::new()
        .route("/v1/pair", post(auth::pair))
        .route("/v1/device/rotate", post(auth::rotate))
        .route("/v1/device/revoke", post(auth::revoke))
        .route("/v1/ingest/overland", post(ingest::overland))
        .route("/v1/days", get(history::days))
        .route(
            "/v1/days/{date}",
            get(history::day_detail).delete(delete::day),
        )
        .route("/v1/points/delete-area", post(delete::area))
        .route("/v1/tracks", get(history::tracks))
        .fallback(not_found)
        .layer(middleware::from_fn_with_state(
            state.clone(),
            auth::require_bearer,
        ))
        .with_state(state)
}
