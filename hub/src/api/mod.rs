//! The `/v1/` API: shared state, the error envelope and the router.
//!
//! Every `/v1/` route except `POST /v1/pair` sits behind [`auth::require_bearer`], which answers
//! 401 `unauthorized` before the route sees the request; an unknown `/v1/` path is 404
//! `not_found` only for a valid bearer.

pub mod delete;
pub mod delete_keys;
pub mod history;
pub mod ingest;
pub mod recovery_gate;
pub mod tiles;
pub mod warm;

use std::io::Write;
use std::path::PathBuf;
use std::pin::Pin;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use axum::body::{Body, Bytes, HttpBody};
use axum::extract::{Extension, Path, Request, State};
use axum::http::{Method, StatusCode, header};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use axum::routing::{MethodRouter, get, post};
use axum::{Json, Router, middleware};
use serde::Serialize;

use crate::auth;
use crate::geo::visits::VisitCache;
use crate::store::{Store, StoreError};

/// How long a request body may take to arrive.
#[derive(Clone, Copy, Debug)]
pub struct BodyDeadline {
    /// Longest wait for the next bytes: a client that stalls is let go after it.
    pub idle: Duration,
    /// Longest time for the whole body, however steadily it arrives.
    pub total: Duration,
}

impl Default for BodyDeadline {
    /// 15 s without a byte, 120 s in all. A full batch from the phone is about 260 kB, so a link
    /// of 20 kbit/s still delivers it, and the open app gives a request up after 120 s as well.
    fn default() -> Self {
        Self {
            idle: Duration::from_secs(15),
            total: Duration::from_secs(120),
        }
    }
}

/// How often an idle hub retries a WAL truncate a reader held back (issue #271).
const WAL_RETRY_INTERVAL: Duration = Duration::from_secs(60);

/// Reads a request body of at most `limit` bytes within the default [`BodyDeadline`].
pub(crate) async fn read_body(
    body: Body,
    limit: usize,
    read_failed: impl FnOnce() -> ApiError,
) -> Result<Bytes, ApiError> {
    read_body_within(body, limit, BodyDeadline::default(), read_failed).await
}

/// [`read_body`] with an explicit deadline.
async fn read_body_within(
    mut body: Body,
    limit: usize,
    deadline: BodyDeadline,
    read_failed: impl FnOnce() -> ApiError,
) -> Result<Bytes, ApiError> {
    let late = || {
        ApiError::new(
            StatusCode::REQUEST_TIMEOUT,
            "request_timeout",
            "request body did not arrive in time",
        )
    };
    let end = tokio::time::Instant::now() + deadline.total;
    let mut bytes = Vec::new();
    loop {
        let wait = end.min(tokio::time::Instant::now() + deadline.idle);
        let next = std::future::poll_fn(|cx| Pin::new(&mut body).poll_frame(cx));
        let frame = tokio::time::timeout_at(wait, next)
            .await
            .map_err(|_| late())?;
        let Some(frame) = frame else {
            return Ok(bytes.into());
        };
        // A dropped connection or a malformed chunk is not a size refusal, and the phone should
        // retry it rather than treat the body as permanently too large.
        let frame =
            frame.map_err(|_| ApiError::invalid_body("the request body could not be read"))?;
        // Trailers carry no body bytes.
        let Ok(data) = frame.into_data() else {
            continue;
        };
        if data.len() > limit - bytes.len() {
            return Err(read_failed());
        }
        bytes.extend_from_slice(&data);
    }
}

/// Whether a body read failed because it went past the limit, as opposed to the stream failing.
pub(crate) fn exceeded_limit(error: &axum::Error) -> bool {
    let mut source: Option<&(dyn std::error::Error + 'static)> = Some(error);
    while let Some(e) = source {
        if e.to_string() == "length limit exceeded" {
            return true;
        }
        source = e.source();
    }
    false
}

async fn limit_legacy_mutation_body(
    State(state): State<ApiState>,
    request: Request,
    next: Next,
) -> Result<Response, ApiError> {
    let request = if recovery_gate::is_history_mutation(request.method(), request.uri().path()) {
        buffer_history_body_within(request, state.body_deadline).await?
    } else {
        request
    };
    Ok(next.run(request).await)
}

pub(crate) async fn buffer_history_body(request: Request) -> Result<Request, ApiError> {
    buffer_history_body_within(request, BodyDeadline::default()).await
}

/// Receives the whole body of a history mutation before its handler runs.
async fn buffer_history_body_within(
    request: Request,
    deadline: BodyDeadline,
) -> Result<Request, ApiError> {
    let (parts, body) = request.into_parts();
    let bytes = read_body_within(body, ingest::BODY_LIMIT, deadline, || {
        ApiError::new(
            StatusCode::PAYLOAD_TOO_LARGE,
            "payload_too_large",
            format!("body above {} bytes", ingest::BODY_LIMIT),
        )
    })
    .await?;
    Ok(Request::from_parts(parts, Body::from(bytes)))
}

/// Writes one line to stderr, ignoring a failed write: `eprintln!` panics when stderr is closed,
/// which would drop the connection without a reply.
pub fn log_stderr(line: &str) {
    let _ = writeln!(std::io::stderr().lock(), "{line}");
}

/// Fixed label for a request method: the supported methods by name, `OTHER` for anything else,
/// because an extension method can carry arbitrary caller text.
fn method_label(method: &Method) -> &'static str {
    match *method {
        Method::GET => "GET",
        Method::POST => "POST",
        Method::DELETE => "DELETE",
        Method::HEAD => "HEAD",
        Method::OPTIONS => "OPTIONS",
        Method::PUT => "PUT",
        Method::PATCH => "PATCH",
        _ => "OTHER",
    }
}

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

/// State shared by the API handlers: the database, opened on first use, the clock and the
/// background day geometry warmer (`warm`), which test states leave off unless asked.
#[derive(Clone)]
pub struct ApiState {
    inner: Arc<Inner>,
    warmer_access: WarmerAccess,
    body_deadline: BodyDeadline,
}

#[derive(Clone)]
enum WarmerAccess {
    Unmanaged,
    Managed(recovery_gate::RecoveryGate),
    Worker(recovery_gate::RecoveryGate),
}

struct Inner {
    database: PathBuf,
    store: Mutex<Option<Store>>,
    /// A second connection that only reads, kept outside the store lock (WAL readers never wait
    /// for the writer).
    reader: Mutex<Option<rusqlite::Connection>>,
    clock: Clock,
    visits: Arc<VisitCache>,
    warmer: Option<warm::Warmer>,
    pair_throttle: Mutex<auth::PairThrottle>,
}

impl ApiState {
    /// State for the database at `database` with the system clock and the background warmer.
    pub fn new(database: PathBuf) -> Self {
        Self::build(database, system_clock(), true)
    }

    /// State with an explicit clock and no background warmer (tests warm explicitly).
    pub fn with_clock(database: PathBuf, clock: Clock) -> Self {
        Self::build(database, clock, false)
    }

    /// State with an explicit clock and the background warmer.
    pub fn with_clock_and_warmer(database: PathBuf, clock: Clock) -> Self {
        Self::build(database, clock, true)
    }

    fn build(database: PathBuf, clock: Clock, warmer: bool) -> Self {
        Self {
            inner: Arc::new(Inner {
                database,
                store: Mutex::new(None),
                reader: Mutex::new(None),
                clock,
                visits: Arc::default(),
                warmer: warmer.then(warm::Warmer::default),
                pair_throttle: Mutex::default(),
            }),
            warmer_access: WarmerAccess::Unmanaged,
            body_deadline: BodyDeadline::default(),
        }
    }

    /// The same state with another deadline for the bodies of history mutations on a plain hub
    /// (tests).
    pub fn with_body_deadline(mut self, deadline: BodyDeadline) -> Self {
        self.body_deadline = deadline;
        self
    }

    fn warmer(&self) -> Option<&warm::Warmer> {
        self.inner.warmer.as_ref()
    }

    /// Runs the one-off rewrite that clears what an older hub deleted without secure delete
    /// ([`crate::store::scrub_once`]) in the background on a connection of its own, holding
    /// neither the store lock nor (on a managed hub) an admission, so readiness and requests never
    /// wait for it: reads go on from the WAL, and a write meanwhile waits on SQLite's busy timeout
    /// like any other. The store is opened (and migrated) first, so its own open never meets the
    /// rewrite. The outcome is logged; a rewrite that fails is retried at the next start. Also
    /// starts the timer that retries an owed WAL truncate on an idle hub
    /// ([`crate::store::retry_owed_truncate`]).
    pub fn scrub_in_background(&self) {
        let worker = match &self.warmer_access {
            WarmerAccess::Managed(gate) => Self {
                inner: Arc::clone(&self.inner),
                warmer_access: WarmerAccess::Worker(gate.clone()),
                body_deadline: self.body_deadline,
            },
            _ => self.clone(),
        };
        let database = self.inner.database.clone();
        tokio::spawn(async move {
            // A cheap look first: a hub that has rewritten (or created) its file takes no lock.
            let pending = tokio::task::spawn_blocking(move || {
                open_reader(&database)
                    .and_then(|conn| {
                        crate::store::resume_wal_cleanup(&conn);
                        Ok(crate::store::scrub_pending(&conn)?)
                    })
                    .unwrap_or(true)
            })
            .await
            .unwrap_or(true);
            let timer = worker.clone();
            tokio::spawn(async move {
                loop {
                    tokio::time::sleep(WAL_RETRY_INTERVAL).await;
                    if crate::store::any_truncate_owed() {
                        let _ = timer.with_store(|_| Ok(())).await;
                    }
                }
            });
            if !pending {
                return;
            }
            if worker.with_store(|_| Ok(())).await.is_err() {
                log_stderr(
                    "trackex-hub: could not rewrite the database to clear deleted history \
                     (store not opened); retrying at the next start",
                );
                return;
            }
            let database = worker.inner.database.clone();
            let _ = tokio::task::spawn_blocking(move || {
                match crate::store::open_for_scrub(&database) {
                    Ok(conn) => crate::store::scrub_logged(&conn),
                    Err(e) => log_stderr(&format!(
                        "trackex-hub: could not rewrite the database to clear deleted history \
                         ({e}); retrying at the next start"
                    )),
                }
            })
            .await;
        });
    }

    /// Asks the background warmer (started on first use, on the current Tokio runtime) for a pass
    /// over the days without geometry, rebuilding the `unreadable` ones first; nothing without a
    /// warmer.
    pub fn nudge_warmer(&self, unreadable: Vec<String>) {
        if let Some(warmer) = self.warmer() {
            if let WarmerAccess::Managed(gate) = &self.warmer_access {
                // Only the background clone acquires its own admission. HTTP handlers
                // already hold it through the middleware when they use the shared store.
                let worker = Self {
                    inner: Arc::clone(&self.inner),
                    warmer_access: WarmerAccess::Worker(gate.clone()),
                    body_deadline: self.body_deadline,
                };
                warm::nudge(&worker, warmer, unreadable);
            } else {
                warm::nudge(self, warmer, unreadable);
            }
        }
    }

    /// The current time in UTC milliseconds.
    pub fn now_ms(&self) -> i64 {
        (self.inner.clock)()
    }

    /// The clock itself, for store work that must read the time once it runs.
    pub fn clock(&self) -> Clock {
        Arc::clone(&self.inner.clock)
    }

    /// Runs `f` on the `/v1/pair` failure back-off (in memory, never held across an await).
    pub fn pair_throttle<T>(&self, f: impl FnOnce(&mut auth::PairThrottle) -> T) -> T {
        let mut throttle = self
            .inner
            .pair_throttle
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        f(&mut throttle)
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
        let admission = match &self.warmer_access {
            WarmerAccess::Worker(gate) => Some(gate.admit_warmer().await?),
            _ => None,
        };
        let inner = Arc::clone(&self.inner);
        tokio::task::spawn_blocking(move || {
            let _admission = admission;
            let mut guard = inner.store.lock().unwrap_or_else(PoisonError::into_inner);
            if guard.is_none() {
                *guard = Some(Store::open(&inner.database).map_err(ApiError::unavailable)?);
            }
            let store = guard.as_mut().expect("store opened above");
            let result = f(store).map_err(ApiError::internal);
            crate::store::retry_owed_truncate(store.conn());
            result
        })
        .await
        .map_err(|_| ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "task failed"))?
    }

    /// Runs a recovery-aware store operation while using the witness lock admitted by the
    /// outer request middleware. The callback must not reacquire the witness flock.
    pub(crate) async fn with_recovery_store<T, F>(
        &self,
        admission: Arc<recovery_gate::ManagedAdmission>,
        f: F,
    ) -> Result<T, ApiError>
    where
        T: Send + 'static,
        F: FnOnce(
                &mut Store,
                &mut crate::recovery::witness::Witness,
                &mut crate::recovery::TrustedHead,
            ) -> Result<T, ApiError>
            + Send
            + 'static,
    {
        let inner = Arc::clone(&self.inner);
        tokio::task::spawn_blocking(move || {
            let mut guard = inner.store.lock().unwrap_or_else(PoisonError::into_inner);
            if guard.is_none() {
                *guard = Some(Store::open(&inner.database).map_err(ApiError::unavailable)?);
            }
            let store = guard.as_mut().expect("store opened above");
            let result = admission.with_witness(|witness, head| f(store, witness, head));
            crate::store::retry_owed_truncate(store.conn());
            result
        })
        .await
        .map_err(|_| ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "task failed"))?
    }
}

impl ApiState {
    /// Runs `f` in one read transaction (one WAL snapshot) on the read-only connection, in a
    /// blocking task, without the store lock, so a long read never holds up ingest. The store is
    /// opened first if needed, so the schema is migrated before anything reads it.
    pub async fn with_reader<T, F>(&self, f: F) -> Result<T, ApiError>
    where
        T: Send + 'static,
        F: FnOnce(&rusqlite::Connection) -> Result<T, StoreError> + Send + 'static,
    {
        let inner = Arc::clone(&self.inner);
        tokio::task::spawn_blocking(move || {
            let mut reader = inner.reader.lock().unwrap_or_else(PoisonError::into_inner);
            if reader.is_none() {
                {
                    let mut store = inner.store.lock().unwrap_or_else(PoisonError::into_inner);
                    if store.is_none() {
                        *store = Some(Store::open(&inner.database).map_err(ApiError::unavailable)?);
                    }
                }
                *reader = Some(open_reader(&inner.database).map_err(ApiError::unavailable)?);
            }
            let conn = reader.as_mut().expect("reader opened above");
            let read = || -> Result<T, StoreError> {
                let tx = conn.transaction()?;
                let value = f(&tx)?;
                tx.commit()?;
                Ok(value)
            };
            read().map_err(ApiError::internal)
        })
        .await
        .map_err(|_| ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "task failed"))?
    }
}

impl ApiState {
    /// Runs `f` in one read transaction on a read-only connection of its own, in a blocking task:
    /// for a read of the whole history, which would hold up the other reads on the shared
    /// connection. The store is opened (and migrated) by then, since the bearer was checked in it.
    pub(crate) async fn with_snapshot<T, F>(&self, f: F) -> Result<T, ApiError>
    where
        T: Send + 'static,
        F: FnOnce(&rusqlite::Connection) -> Result<T, StoreError> + Send + 'static,
    {
        let database = self.inner.database.clone();
        tokio::task::spawn_blocking(move || {
            let mut conn = open_reader(&database).map_err(ApiError::unavailable)?;
            let read = || -> Result<T, StoreError> {
                let tx = conn.transaction()?;
                let value = f(&tx)?;
                tx.commit()?;
                Ok(value)
            };
            read().map_err(ApiError::internal)
        })
        .await
        .map_err(|_| ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "task failed"))?
    }
}

/// A connection to the store that refuses writes (`query_only`), waiting for a writer's lock
/// like the store's own.
fn open_reader(database: &std::path::Path) -> Result<rusqlite::Connection, StoreError> {
    let conn = rusqlite::Connection::open_with_flags(
        database,
        rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    conn.busy_timeout(std::time::Duration::from_secs(5))?;
    conn.pragma_update(None, "query_only", true)?;
    Ok(conn)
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
        log_stderr(&format!("trackex-hub: {e}"));
        Self::new(
            StatusCode::INTERNAL_SERVER_ERROR,
            "internal",
            "internal error; retry later",
        )
    }

    /// 503 `not_ready`, logging the cause on stderr.
    pub fn unavailable(e: StoreError) -> Self {
        log_stderr(&format!("trackex-hub: {e}"));
        Self::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "not_ready",
            "database unavailable; retry later",
        )
    }

    /// A recovery operation failed closed. Operation-ID reuse is a client conflict; all other
    /// witness failures mean the managed history cannot safely acknowledge this request.
    pub(crate) fn recovery(e: crate::recovery::witness::Error) -> Self {
        log_stderr(&format!("trackex-hub: recovery operation: {e}"));
        if e.0 == "operation ID reused" {
            Self::new(
                StatusCode::CONFLICT,
                "operation_id_reused",
                "the operation ID was already used",
            )
        } else if e.0 == crate::recovery::witness::HISTORY_CHANGED {
            Self::new(
                StatusCode::CONFLICT,
                "history_recovery_changed",
                "history recovery changed",
            )
        } else {
            Self::new(
                StatusCode::SERVICE_UNAVAILABLE,
                "history_unavailable",
                "history recovery proof is unavailable",
            )
        }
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

/// Longest message the error schema allows, in characters.
const MAX_MESSAGE_CHARS: usize = 1024;

/// `message` cut to the schema's limit (ending in `...` when cut), so the phone always gets the
/// envelope and its code.
fn bounded_message(message: &str) -> std::borrow::Cow<'_, str> {
    if message.chars().nth(MAX_MESSAGE_CHARS).is_none() {
        return message.into();
    }
    let mut cut: String = message.chars().take(MAX_MESSAGE_CHARS - 3).collect();
    cut.push_str("...");
    cut.into()
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let body = Envelope {
            error: Detail {
                code: self.code,
                message: &bounded_message(&self.message),
            },
        };
        let mut response = (self.status, Json(body)).into_response();
        response.extensions_mut().insert(ErrorCode(self.code));
        if matches!(
            self.code,
            "history_unavailable" | "history_recovery_changed" | "operation_id_reused"
        ) {
            response.headers_mut().insert(
                header::CACHE_CONTROL,
                axum::http::HeaderValue::from_static("no-store"),
            );
        }
        response
    }
}

/// The error code of a reply, kept in its extensions so the request log can name it.
#[derive(Debug, Clone, Copy)]
struct ErrorCode(&'static str);

/// The authenticated device of a reply, kept in its extensions so the request log can name it.
#[derive(Debug, Clone)]
pub struct DeviceTag(pub String);

/// The first 8 characters of a device id: all the request log says about who called.
pub fn device_prefix(device_id: &str) -> String {
    device_id.chars().take(8).collect()
}

/// The route template of a `/v1/` path, so the log never carries a date or other path value;
/// anything the router does not know is `unmatched`.
fn route_template(path: &str) -> &'static str {
    match path {
        "/v1/pair" => "/v1/pair",
        "/v1/device/rotate" => "/v1/device/rotate",
        "/v1/device/revoke" => "/v1/device/revoke",
        "/v1/ingest/overland" => "/v1/ingest/overland",
        ingest::WATCH_GAPS_PATH => ingest::WATCH_GAPS_PATH,
        "/v1/days" => "/v1/days",
        "/v1/points/delete-area" => "/v1/points/delete-area",
        "/v1/points/delete-keys" => "/v1/points/delete-keys",
        "/v1/history/status" => "/v1/history/status",
        "/v1/tracks" => "/v1/tracks",
        "/v1/tiles/summary" => "/v1/tiles/summary",
        _ if path
            .strip_prefix("/v1/history/inputs/")
            .is_some_and(|id| !id.is_empty() && !id.contains('/')) =>
        {
            "/v1/history/inputs/{operation_id}"
        }
        _ => match (
            path.strip_prefix("/v1/history/deletions/"),
            path.strip_prefix("/v1/days/"),
            path.strip_prefix("/v1/tiles/"),
        ) {
            (Some(operation_id), _, _)
                if !operation_id.is_empty() && !operation_id.contains('/') =>
            {
                "/v1/history/deletions/{operation_id}"
            }
            (_, Some(date), _) if !date.is_empty() && !date.contains('/') => "/v1/days/{date}",
            (_, _, Some(key))
                if key.split('/').count() == 3 && key.split('/').all(|p| !p.is_empty()) =>
            {
                "/v1/tiles/{z}/{x}/{y}"
            }
            _ => "unmatched",
        },
    }
}

/// One request log line: method, route template, status, error code, duration and device
/// prefix. It never carries a body, coordinates, a circle, a bearer or an invitation code.
fn request_line(
    method: &str,
    route: &str,
    status: u16,
    code: Option<&str>,
    millis: u128,
    device: Option<&str>,
) -> String {
    format!(
        "trackex-hub: request {method} {route} {status} code={} {millis}ms device={}",
        code.unwrap_or("-"),
        device.unwrap_or("-")
    )
}

/// Middleware: writes one stderr line per `/v1/` request, whatever the outcome, including the
/// 401s answered before a route runs. It is the outermost layer of both routers, so a managed hub's
/// refusals in [`recovery_gate::admit_request`] have a line too.
async fn log_request(request: Request, next: Next) -> Response {
    let path = request.uri().path();
    if !(path == "/v1" || path.starts_with("/v1/")) {
        return next.run(request).await;
    }
    let route = route_template(path);
    let method = request.method().clone();
    let started = Instant::now();
    let response = next.run(request).await;
    let code = response.extensions().get::<ErrorCode>().map(|c| c.0);
    let device = response
        .extensions()
        .get::<DeviceTag>()
        .map(|d| device_prefix(&d.0));
    log_stderr(&request_line(
        method_label(&method),
        route,
        response.status().as_u16(),
        code,
        started.elapsed().as_millis(),
        device.as_deref(),
    ));
    response
}

/// Response header carrying [`StoreMark`]: `<instance>.<deletions>`.
pub const STORE_MARK_HEADER: &str = "trackex-store-mark";

/// Whether a reply to this request carries the store mark: the history reads and the deletes, the replies a
/// phone judges its confirmed deletions by (issue #216).
fn carries_store_mark(method: &Method, path: &str) -> bool {
    match *method {
        Method::GET => {
            path == "/v1/days"
                || path == "/v1/tracks"
                || (path.starts_with("/v1/days/") && !path[9..].contains('/'))
        }
        Method::DELETE => path.starts_with("/v1/days/"),
        Method::POST => path == "/v1/points/delete-area",
        _ => false,
    }
}

/// Middleware (a hub without managed recovery): adds `Trackex-Store-Mark: <instance>.<deletions>` to a
/// successful or 304 history read and to a successful delete. The mark is the `store_mark` row, which a
/// restart keeps and an older copy of the database lacks or holds a lower count in. A failed read leaves the
/// header out, which a phone treats as an older hub. One indexed single-row read; no write.
async fn add_store_mark(State(state): State<ApiState>, request: Request, next: Next) -> Response {
    let wanted = carries_store_mark(request.method(), request.uri().path());
    let mut response = next.run(request).await;
    if !wanted || !(response.status().is_success() || response.status() == StatusCode::NOT_MODIFIED)
    {
        return response;
    }
    let mark = state
        .with_reader(|conn| {
            Ok(conn
                .query_row(
                    "SELECT instance, deletions FROM store_mark WHERE singleton = 1",
                    [],
                    |row| {
                        Ok(format!(
                            "{}.{}",
                            row.get::<_, String>(0)?,
                            row.get::<_, i64>(1)?
                        ))
                    },
                )
                .ok())
        })
        .await;
    if let Ok(Some(mark)) = mark
        && let Ok(value) = header::HeaderValue::from_str(&mark)
    {
        response.headers_mut().insert(STORE_MARK_HEADER, value);
    }
    response
}

async fn not_found() -> ApiError {
    ApiError::new(StatusCode::NOT_FOUND, "not_found", "unknown route")
}

/// The `/v1/` routes, with bearer authentication on all but `POST /v1/pair`.
pub fn router(state: ApiState) -> Router {
    router_with_recovery_status(state, false).layer(middleware::from_fn(log_request))
}

/// Every `/v1/` route of a plain hub or, with `managed`, of one with managed recovery: method, path
/// template and handler. [`router_with_recovery_status`] builds the router from this table before
/// it adds the bearer layer. A layer covers only the routes added before it, so a new route goes
/// here and nowhere else; the bearer tests read the same table ([`v1_route_list`]).
fn v1_routes(managed: bool) -> Vec<(Method, &'static str, MethodRouter<ApiState>)> {
    let delete_keys = if managed {
        post(delete_keys::keys)
    } else {
        post(delete::legacy_keys)
    };
    let mut routes = vec![
        (Method::POST, "/v1/pair", post(auth::pair)),
        (Method::POST, "/v1/device/rotate", post(auth::rotate)),
        (Method::POST, "/v1/device/revoke", post(auth::revoke)),
        (Method::POST, "/v1/ingest/overland", post(ingest::overland)),
        (
            Method::POST,
            ingest::WATCH_GAPS_PATH,
            post(ingest::overland),
        ),
        (Method::GET, "/v1/days", get(history::days)),
        (Method::GET, "/v1/days/{date}", get(history::day_detail)),
        (
            Method::DELETE,
            "/v1/days/{date}",
            axum::routing::delete(delete::day),
        ),
        (Method::POST, "/v1/points/delete-area", post(delete::area)),
        (Method::POST, "/v1/points/delete-keys", delete_keys),
        (Method::GET, "/v1/tracks", get(history::tracks)),
        (Method::GET, "/v1/tiles/summary", get(tiles::summary)),
        (Method::GET, "/v1/tiles/{z}/{x}/{y}", get(tiles::tile)),
    ];
    if managed {
        routes.extend([
            (Method::GET, "/v1/history/status", get(recovery_status)),
            (
                Method::GET,
                "/v1/history/deletions/{operation_id}",
                get(deletion_receipt),
            ),
            (
                Method::GET,
                "/v1/history/inputs/{operation_id}",
                get(input_receipt),
            ),
        ]);
    }
    routes
}

/// Method and path template of every `/v1/` route, for the tests that go through all of them.
#[doc(hidden)]
pub fn v1_route_list(managed: bool) -> Vec<(Method, &'static str)> {
    v1_routes(managed)
        .into_iter()
        .map(|(method, path, _)| (method, path))
        .collect()
}

fn router_with_recovery_status(state: ApiState, include_recovery_status: bool) -> Router {
    let routes = v1_routes(include_recovery_status)
        .into_iter()
        .fold(Router::<ApiState>::new(), |router, (_, path, handler)| {
            router.route(path, handler)
        });
    let routes = routes.fallback(not_found);
    let routes = if include_recovery_status {
        routes
    } else {
        routes
            .layer(middleware::from_fn_with_state(
                state.clone(),
                limit_legacy_mutation_body,
            ))
            .layer(middleware::from_fn_with_state(
                state.clone(),
                add_store_mark,
            ))
    };
    routes
        .layer(middleware::from_fn_with_state(
            state.clone(),
            auth::require_bearer,
        ))
        .with_state(state)
}

#[derive(Serialize)]
struct RecoveryStatus {
    identity: String,
    generation: u64,
    revision: u64,
}

async fn recovery_status(
    Extension(head): Extension<crate::recovery::TrustedHead>,
) -> Json<RecoveryStatus> {
    Json(RecoveryStatus {
        identity: head.identity,
        generation: head.generation,
        revision: head.revision,
    })
}

#[derive(Serialize)]
struct DeletionReceiptResponse {
    recovery_id: String,
    operation_id: String,
    generation: u64,
    revision: u64,
    removed: usize,
    suppressed: usize,
    kept: usize,
}

async fn deletion_receipt(
    State(state): State<ApiState>,
    Extension(admission): Extension<Arc<recovery_gate::ManagedAdmission>>,
    Path(operation_id): Path<String>,
) -> Result<Json<DeletionReceiptResponse>, ApiError> {
    if !crate::store::points::is_run_token(&operation_id) {
        return Err(ApiError::new(
            StatusCode::NOT_FOUND,
            "not_found",
            "unknown deletion receipt",
        ));
    }
    let receipt = state
        .with_recovery_store(admission, move |store, witness, _| {
            witness
                .deletion_receipt(store.conn_mut(), &operation_id)
                .map_err(ApiError::recovery)
        })
        .await?
        .ok_or_else(|| {
            ApiError::new(
                StatusCode::NOT_FOUND,
                "not_found",
                "unknown deletion receipt",
            )
        })?;
    Ok(Json(DeletionReceiptResponse {
        recovery_id: receipt.identity,
        operation_id: receipt.operation_id,
        generation: receipt.generation,
        revision: receipt.revision,
        removed: receipt.removed,
        suppressed: receipt.suppressed,
        kept: receipt.kept,
    }))
}

async fn input_receipt(
    State(state): State<ApiState>,
    Extension(admission): Extension<Arc<recovery_gate::ManagedAdmission>>,
    Path(operation_id): Path<String>,
) -> Result<Json<crate::recovery::InputReceiptSummary>, ApiError> {
    let unknown = || ApiError::new(StatusCode::NOT_FOUND, "not_found", "unknown input receipt");
    if !crate::store::points::is_run_token(&operation_id) {
        return Err(unknown());
    }
    state
        .with_recovery_store(admission, move |store, witness, _| {
            witness
                .input_receipt(store.conn_mut(), &operation_id)
                .map_err(ApiError::recovery)
        })
        .await?
        .map(Json)
        .ok_or_else(unknown)
}

/// Routes for a configured recovery history. Admission is outermost: a held authority answers
/// before anything opens the SQLite database, an unrecognised bearer is refused through a
/// read-only lookup before any proof work, and pairing and the store open only after the proof.
pub fn managed_router(mut state: ApiState, gate: recovery_gate::RecoveryGate) -> Router {
    state.warmer_access = WarmerAccess::Managed(gate.clone());
    if tokio::runtime::Handle::try_current().is_ok() {
        state.nudge_warmer(Vec::new());
        state.scrub_in_background();
    }
    let gate = recovery_gate::GateState {
        gate,
        api: state.clone(),
    };
    Router::new()
        .merge(router_with_recovery_status(state, true))
        .layer(middleware::from_fn_with_state(
            gate,
            recovery_gate::admit_request,
        ))
        .layer(middleware::from_fn(log_request))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Review residual: an error message over the schema's 1,024 characters is cut, not dropped.
    #[tokio::test]
    async fn error_messages_are_cut_to_the_schema_limit() {
        let long = "\u{e9}".repeat(5000);
        let response = ApiError::invalid_body(long).into_response();
        let bytes = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap();
        let value: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        let message = value["error"]["message"].as_str().unwrap();
        assert_eq!(message.chars().count(), 1024);
        assert!(message.ends_with("..."));
        assert_eq!(value["error"]["code"], "invalid_body");
        let exact = "a".repeat(1024);
        assert_eq!(bounded_message(&exact), exact);
    }

    /// Issue #271: the one-off rewrite runs on its own connection, so a store request does not
    /// wait for it, here while another writer holds the rewrite back; once that writer lets go
    /// the rewrite completes.
    #[tokio::test(flavor = "multi_thread")]
    async fn scrub_in_background_holds_no_store_lock() {
        let dir = std::env::temp_dir().join(format!("trackex-scrub-bg-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("hub.sqlite");
        {
            // An older hub's file: WAL, migrated, never rewritten.
            let mut conn = rusqlite::Connection::open(&path).unwrap();
            conn.pragma_update(None, "journal_mode", "WAL").unwrap();
            crate::store::migrations::migrate(&mut conn).unwrap();
        }
        let state = ApiState::with_clock(path.clone(), Arc::new(|| 0));
        state.with_store(|_| Ok(())).await.unwrap();
        let writer = rusqlite::Connection::open(&path).unwrap();
        writer.execute_batch("BEGIN IMMEDIATE").unwrap();
        state.scrub_in_background();
        tokio::time::sleep(Duration::from_millis(500)).await;
        let started = std::time::Instant::now();
        state.with_store(|_| Ok(())).await.unwrap();
        let waited = started.elapsed();
        writer.execute_batch("COMMIT").unwrap();
        assert!(
            waited < Duration::from_secs(2),
            "a request waited {waited:?}"
        );
        let mut done = false;
        for _ in 0..100 {
            // A fresh connection each look: one reads the vacuum mode once, when it first opens.
            if !crate::store::scrub_pending(&open_reader(&path).unwrap()).unwrap() {
                done = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        assert!(done, "the rewrite never completed");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn route_templates_hide_path_values() {
        assert_eq!(route_template("/v1/days"), "/v1/days");
        assert_eq!(route_template("/v1/days/2026-06-14"), "/v1/days/{date}");
        assert_eq!(
            route_template("/v1/history/deletions/private-operation-id"),
            "/v1/history/deletions/{operation_id}"
        );
        assert_eq!(route_template("/v1/days/"), "unmatched");
        assert_eq!(route_template("/v1/days/a/b"), "unmatched");
        assert_eq!(route_template("/v1/ingest/overland"), "/v1/ingest/overland");
        assert_eq!(route_template("/v1/secret-token-value"), "unmatched");
        assert_eq!(
            route_template("/v1/tiles/13/4400/2800"),
            "/v1/tiles/{z}/{x}/{y}"
        );
        assert_eq!(route_template("/v1/tiles/13/4400"), "unmatched");
        assert_eq!(route_template("/v1/tiles/summary"), "/v1/tiles/summary");
        assert_eq!(route_template("/v1/tiles/13//2800"), "unmatched");
    }

    #[test]
    fn request_line_has_the_agreed_fields_only() {
        let line = request_line(
            "POST",
            "/v1/ingest/overland",
            400,
            Some("invalid_body"),
            12,
            Some("0123abcd"),
        );
        assert_eq!(
            line,
            "trackex-hub: request POST /v1/ingest/overland 400 code=invalid_body 12ms device=0123abcd"
        );
        let line = request_line("GET", "/v1/days", 200, None, 3, None);
        assert_eq!(
            line,
            "trackex-hub: request GET /v1/days 200 code=- 3ms device=-"
        );
    }

    #[test]
    fn unsupported_methods_are_logged_as_other() {
        assert_eq!(method_label(&Method::POST), "POST");
        assert_eq!(method_label(&Method::GET), "GET");
        let custom = Method::from_bytes(b"SECRET-TEXT").expect("valid token");
        assert_eq!(method_label(&custom), "OTHER");
        assert_eq!(method_label(&Method::TRACE), "OTHER");
    }

    #[test]
    fn device_prefix_is_eight_characters() {
        assert_eq!(device_prefix("0123456789abcdef"), "01234567");
        assert_eq!(device_prefix("abc"), "abc");
    }

    #[test]
    fn error_replies_carry_their_code() {
        let response = ApiError::unauthorized().into_response();
        assert_eq!(
            response.extensions().get::<ErrorCode>().map(|c| c.0),
            Some("unauthorized")
        );
    }
}
