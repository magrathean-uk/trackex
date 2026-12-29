//! Interface 5: `DELETE /v1/days/{date}` and `POST /v1/points/delete-area`.
//!
//! Both run in one transaction: they remove the matching points, record each removed point's
//! idempotency key (device, timestamp, source; no coordinates) in `deleted_keys` so ingest never
//! recreates it, set `break_before` on every remaining point that followed a removed point in its
//! source sequence, and clear the geometry and take the bounds of every day that changed; every
//! other local day a new tombstone falls inside (any UTC offset) has its geometry cleared and its
//! generation raised. The background warmer builds the cleared days again, so no deletion holds
//! the store lock for a build. Delete-area also sets
//! `break_before` where a remaining raw edge crosses the circle and `keep` per interface 3 rule 5
//! against the circle. The circle itself is never stored or logged.
//!
//! An area deletion has to look at every stored point. On a plain hub it reads them from a
//! snapshot of its own before it takes the writer lock ([`AreaRead`]), so sign-in, uploads and
//! history reads go on meanwhile.
//!
//! The neighbour relation is the one of `tools/contract/reference.py`: points grouped by source
//! across all days and devices, each group in (timestamp, device) order. Geometry is drawn per
//! local day, so with mixed UTC offsets a drawn edge can join two points that are not neighbours
//! in that order, and a point of another source between two points stops them being joined only
//! until an import undo removes it. Delete-area therefore also checks every pair of consecutive
//! points of one source on each day near the circle and applies the same break and `keep` rule to
//! it (interface 5), so no line at any level enters the cleared circle. With a cutoff
//! (`before_ms`) neither rule touches an edge that reaches a point recorded at or after it: the
//! deletion was made before that route existed.

use std::collections::{BTreeMap, BTreeSet};

use axum::Json;
use axum::body::Body;
use axum::extract::rejection::PathRejection;
use axum::extract::{Extension, Path, State};
use axum::http::{HeaderMap, StatusCode};
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use serde::{Deserialize, Serialize};

use super::delete_keys::{delete_keys_tx, parse_keys};
use super::ingest::BODY_LIMIT;
use super::{ApiError, ApiState, log_stderr, recovery_gate};
use crate::auth::Device;
use crate::geo::gaps::DeletedGaps;
use crate::geo::{KEEP_MARGIN_M, MAX_CIRCLE_RADIUS_M, SEGMENT_GAP_MS, edge_circle_gap, parse_date};
use crate::recovery::PointKey;
use crate::store::points::Source;
use crate::store::{StoreError, auth, geometry, tiles};

/// Smallest accepted delete-area radius, metres.
pub const MIN_RADIUS_M: f64 = 10.0;
/// Largest accepted delete-area radius, metres.
pub const MAX_RADIUS_M: f64 = MAX_CIRCLE_RADIUS_M;

/// The only success reply.
#[derive(Debug, Serialize)]
pub struct Deleted {
    pub deleted: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    receipt_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    applied_revision: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    suppressed: Option<usize>,
}

/// A delete-area circle (`delete-area.schema.json`).
#[derive(Clone, Copy, Debug, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Circle {
    pub lat: f64,
    pub lon: f64,
    pub radius_m: f64,
}

impl Circle {
    /// Gap from the edge `a`-`b` (lat, lon) to the rim; negative when the edge enters.
    fn edge_gap(&self, a: (f64, f64), b: (f64, f64)) -> f64 {
        edge_circle_gap(a, b, (self.lat, self.lon), self.radius_m)
    }
}

/// `DELETE /v1/days/{date}`: removes every point of that local day, all sources.
pub async fn day(
    State(state): State<ApiState>,
    path: Result<Path<String>, PathRejection>,
    Extension(device): Extension<Device>,
    admission: Option<Extension<std::sync::Arc<recovery_gate::ManagedAdmission>>>,
    headers: HeaderMap,
    body: Body,
) -> Result<Json<Deleted>, ApiError> {
    let Ok(Path(date)) = path else {
        return Err(invalid_date());
    };
    if parse_date(&date).is_none() {
        return Err(invalid_date());
    }
    let (deleted, receipt_fields) = if let Some(Extension(admission)) = admission {
        let operation_id = managed_operation_id(&headers)?;
        let bytes = body_bytes(body).await?;
        let own = parse_managed_day(&bytes)?;
        let authorisation = authorisation(&headers, own, &device.device_id)?;
        let receipt = state
            .with_recovery_store(admission, move |store, witness, head| {
                let receipt = witness
                    .delete_day_authorised(store.conn_mut(), &operation_id, &date, &authorisation)
                    .map_err(ApiError::recovery)?;
                *head = witness.read(store.conn_mut()).map_err(ApiError::recovery)?;
                crate::store::truncate_wal(store.conn());
                Ok(receipt)
            })
            .await?;
        (
            receipt.removed.len(),
            Some((
                receipt.operation_id,
                receipt.revision,
                receipt.suppressed.len(),
            )),
        )
    } else {
        // Issue #216: an optional body `{"before_ms": n}` limits the deletion to points before `n`. No body is
        // the whole day, as before.
        let before_ms = parse_day_cutoff(&body_bytes(body).await?)?;
        let deleted = with_delete_transaction(&state, &device, move |tx| {
            Ok(
                apply_tx(tx, Target::Day(&date), &BTreeSet::new(), before_ms)?
                    .removed
                    .len(),
            )
        })
        .await?;
        (deleted, None)
    };
    state.nudge_warmer(Vec::new());
    log_stderr(&format!("trackex-hub: delete day deleted={deleted}"));
    let (receipt_id, applied_revision, suppressed) = receipt_fields
        .map(|(id, revision, count)| (Some(id), Some(revision), Some(count)))
        .unwrap_or((None, None, None));
    Ok(Json(Deleted {
        deleted,
        receipt_id,
        applied_revision,
        suppressed,
    }))
}

/// `POST /v1/points/delete-area` with `{"lat","lon","radius_m"}`.
pub async fn area(
    State(state): State<ApiState>,
    Extension(device): Extension<Device>,
    admission: Option<Extension<std::sync::Arc<recovery_gate::ManagedAdmission>>>,
    headers: HeaderMap,
    body: Body,
) -> Result<Json<Deleted>, ApiError> {
    let bytes = body_bytes(body).await?;
    let (deleted, receipt_fields) = if let Some(Extension(admission)) = admission {
        let operation_id = managed_operation_id(&headers)?;
        let body = parse_managed_area(&bytes)?;
        let circle = check_circle(Circle {
            lat: body.lat,
            lon: body.lon,
            radius_m: body.radius_m,
        })?;
        let authorisation = authorisation(&headers, body.own_operations, &device.device_id)?;
        let receipt = state
            .with_recovery_store(admission, move |store, witness, head| {
                let receipt = witness
                    .delete_area_authorised(
                        store.conn_mut(),
                        &operation_id,
                        &circle,
                        &authorisation,
                    )
                    .map_err(ApiError::recovery)?;
                *head = witness.read(store.conn_mut()).map_err(ApiError::recovery)?;
                crate::store::truncate_wal(store.conn());
                Ok(receipt)
            })
            .await?;
        (
            receipt.removed.len(),
            Some((
                receipt.operation_id,
                receipt.revision,
                receipt.suppressed.len(),
            )),
        )
    } else {
        let (circle, before_ms) = parse_area(&bytes)?;
        (
            area_beside_requests(&state, &device, circle, before_ms).await?,
            None,
        )
    };
    state.nudge_warmer(Vec::new());
    log_stderr(&format!("trackex-hub: delete area deleted={deleted}"));
    let (receipt_id, applied_revision, suppressed) = receipt_fields
        .map(|(id, revision, count)| (Some(id), Some(revision), Some(count)))
        .unwrap_or((None, None, None));
    Ok(Json(Deleted {
        deleted,
        receipt_id,
        applied_revision,
        suppressed,
    }))
}

#[derive(Serialize)]
pub(super) struct LegacyUndo {
    deleted: usize,
    kept: usize,
}

/// The unmanaged import undo uses the same grant check as day and area deletions.
pub(super) async fn legacy_keys(
    State(state): State<ApiState>,
    Extension(device): Extension<Device>,
    body: Body,
) -> Result<Json<LegacyUndo>, ApiError> {
    let set = parse_keys(&body_bytes(body).await?)?;
    let reply = with_delete_transaction(&state, &device, move |tx| {
        let effects = delete_keys_tx(tx, &set)?;
        Ok(LegacyUndo {
            deleted: effects.removed.len(),
            kept: effects.kept.len(),
        })
    })
    .await?;
    state.nudge_warmer(Vec::new());
    log_stderr(&format!(
        "trackex-hub: delete keys deleted={} kept={}",
        reply.deleted, reply.kept
    ));
    Ok(Json(reply))
}

/// How often an area deletion reads the history outside the store lock before it reads it under
/// the lock instead: each upload near the circle (or another deletion) meanwhile spoils one read.
const AREA_READS: usize = 3;

/// An area deletion on a plain hub: the history is read beside the other requests, and the lock is
/// held only to check that read against what arrived since and to write the result.
async fn area_beside_requests(
    state: &ApiState,
    device: &Device,
    circle: Circle,
    before_ms: Option<i64>,
) -> Result<usize, ApiError> {
    for _ in 0..AREA_READS {
        let read = state
            .with_snapshot(move |conn| AreaRead::new(conn, circle, before_ms))
            .await?;
        if let Some(deleted) = area_attempt(state, device, circle, before_ms, read).await? {
            return Ok(deleted);
        }
    }
    with_delete_transaction(state, device, move |tx| {
        Ok(
            apply_tx(tx, Target::Area(circle), &BTreeSet::new(), before_ms)?
                .removed
                .len(),
        )
    })
    .await
}

/// Applies `read` when it still holds under the writer lock; `None` when it was superseded, in
/// which case nothing is written and no WAL cleanup is requested.
async fn area_attempt(
    state: &ApiState,
    device: &Device,
    circle: Circle,
    before_ms: Option<i64>,
    mut read: AreaRead,
) -> Result<Option<usize>, ApiError> {
    with_checked_delete(
        state,
        device,
        move |tx| {
            if !read.still_holds(tx, circle, before_ms)? {
                return Ok(None);
            }
            let effects = apply_plan(tx, Target::Area(circle), before_ms, read.plan)?;
            Ok(Some(effects.removed.len()))
        },
        Option::is_some,
    )
    .await
}

async fn with_delete_transaction<T: Send + 'static>(
    state: &ApiState,
    device: &Device,
    delete: impl FnOnce(&Transaction<'_>) -> Result<T, StoreError> + Send + 'static,
) -> Result<T, ApiError> {
    with_checked_delete(state, device, delete, |_| true).await
}

/// Runs `delete` under the writer lock after checking the grant. The transaction is committed and
/// the WAL truncated only when `wrote` says the result changed something.
async fn with_checked_delete<T: Send + 'static>(
    state: &ApiState,
    device: &Device,
    delete: impl FnOnce(&Transaction<'_>) -> Result<T, StoreError> + Send + 'static,
    wrote: fn(&T) -> bool,
) -> Result<T, ApiError> {
    let hash = device.bearer_hash();
    let clock = state.clock();
    state
        .with_store(move |store| {
            // Take the SQLite writer lock before checking the grant. The CLI can revoke on a
            // separate connection, and a deletion may have waited for its body or the writer.
            let tx = store
                .conn_mut()
                .transaction_with_behavior(TransactionBehavior::Immediate)?;
            if !auth::recognises(&tx, &hash, &*clock)? {
                return Ok(None);
            }
            let result = delete(&tx)?;
            if wrote(&result) {
                tx.commit()?;
                crate::store::truncate_wal(store.conn());
            }
            Ok(Some(result))
        })
        .await?
        .ok_or_else(ApiError::unauthorized)
}

/// A managed day deletion's optional body (`managed-delete-day.schema.json`).
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ManagedDay {
    #[serde(default)]
    own_operations: Vec<String>,
}

/// A managed area deletion's body (`managed-delete-area.schema.json`): the circle plus the
/// caller's own input operations accepted after the authorised revision.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ManagedArea {
    lat: f64,
    lon: f64,
    radius_m: f64,
    #[serde(default)]
    own_operations: Vec<String>,
}

async fn body_bytes(body: Body) -> Result<axum::body::Bytes, ApiError> {
    axum::body::to_bytes(body, BODY_LIMIT).await.map_err(|_| {
        ApiError::new(
            StatusCode::PAYLOAD_TOO_LARGE,
            "payload_too_large",
            format!("body above {BODY_LIMIT} bytes"),
        )
    })
}

fn managed_operation_id(headers: &HeaderMap) -> Result<String, ApiError> {
    recovery_gate::operation_id(headers).ok_or_else(|| {
        ApiError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "history_unavailable",
            "a stable operation ID is required for this mutation",
        )
    })
}

/// The authorised revision the gate admitted, the listed own operations and the authenticated
/// device, which must have submitted every listed operation; an invalid list is 400
/// `invalid_body`.
fn authorisation(
    headers: &HeaderMap,
    own_operations: Vec<String>,
    device_id: &str,
) -> Result<crate::recovery::witness::DeletionAuthorisation, ApiError> {
    let revision = recovery_gate::authorised_revision(headers).ok_or_else(|| {
        ApiError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "history_unavailable",
            "an authorised history revision is required for this deletion",
        )
    })?;
    crate::recovery::witness::DeletionAuthorisation::new(revision, own_operations, device_id)
        .map_err(|_| {
            ApiError::invalid_body(format!(
                "own_operations must list at most {} distinct operation IDs",
                crate::recovery::witness::MAX_OWN_OPERATIONS
            ))
        })
}

fn invalid_date() -> ApiError {
    ApiError::new(
        StatusCode::BAD_REQUEST,
        "invalid_query",
        "the path date is not YYYY-MM-DD",
    )
}

/// Parses and validates a delete-area body: 400 `invalid_body` when it fails the schema apart
/// from the radius range, 400 `invalid_radius` when the radius is outside 10 to 5000 m.
pub fn parse_circle(bytes: &[u8]) -> Result<Circle, ApiError> {
    require_object(bytes)?;
    let Json(c) =
        Json::<Circle>::from_bytes(bytes).map_err(|e| ApiError::invalid_body(e.body_text()))?;
    check_circle(c)
}

/// A positional array would decode into a struct; every delete body schema says object.
fn require_object(bytes: &[u8]) -> Result<(), ApiError> {
    if bytes.iter().find(|b| !b.is_ascii_whitespace()) != Some(&b'{') {
        return Err(ApiError::invalid_body("body must be a JSON object"));
    }
    Ok(())
}

/// A day deletion's optional body on a plain hub (`delete-day.schema.json`).
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DayRequest {
    #[serde(default, deserialize_with = "present_cutoff")]
    before_ms: Option<i64>,
}

/// A plain hub's delete-area body: the circle plus the optional cutoff (`delete-area.schema.json`).
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AreaRequest {
    lat: f64,
    lon: f64,
    radius_m: f64,
    #[serde(default, deserialize_with = "present_cutoff")]
    before_ms: Option<i64>,
}

/// A `before_ms` member that is present must be an integer: `null` is not the same as leaving it
/// out, which would widen the deletion to every point.
fn present_cutoff<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<i64>, D::Error> {
    i64::deserialize(d).map(Some)
}

/// The greatest `before_ms` the schema allows (`defs.schema.json`).
const MAX_CUTOFF_MS: i64 = 9_007_199_254_740_991;

fn check_cutoff(before_ms: Option<i64>) -> Result<Option<i64>, ApiError> {
    match before_ms {
        Some(ms) if !(0..=MAX_CUTOFF_MS).contains(&ms) => {
            Err(ApiError::invalid_body("before_ms out of range"))
        }
        other => Ok(other),
    }
}

/// A managed day deletion's own operations; an empty body lists none.
fn parse_managed_day(bytes: &[u8]) -> Result<Vec<String>, ApiError> {
    if bytes.is_empty() {
        return Ok(Vec::new());
    }
    require_object(bytes)?;
    let Json(body) =
        Json::<ManagedDay>::from_bytes(bytes).map_err(|e| ApiError::invalid_body(e.body_text()))?;
    Ok(body.own_operations)
}

/// A managed area deletion's body, before the range rules of [`check_circle`]. An empty body is
/// left to the decoder, which reports it as it always has.
fn parse_managed_area(bytes: &[u8]) -> Result<ManagedArea, ApiError> {
    if !bytes.is_empty() {
        require_object(bytes)?;
    }
    let Json(body) = Json::<ManagedArea>::from_bytes(bytes)
        .map_err(|e| ApiError::invalid_body(e.body_text()))?;
    Ok(body)
}

/// An empty body is no cutoff; otherwise `{"before_ms": <integer ms>}`.
fn parse_day_cutoff(bytes: &[u8]) -> Result<Option<i64>, ApiError> {
    if bytes.is_empty() {
        return Ok(None);
    }
    require_object(bytes)?;
    let Json(body) =
        Json::<DayRequest>::from_bytes(bytes).map_err(|e| ApiError::invalid_body(e.body_text()))?;
    check_cutoff(body.before_ms)
}

/// [`parse_circle`] plus the optional `before_ms`: only points with `ts_ms` strictly before it match.
fn parse_area(bytes: &[u8]) -> Result<(Circle, Option<i64>), ApiError> {
    require_object(bytes)?;
    let Json(body) = Json::<AreaRequest>::from_bytes(bytes)
        .map_err(|e| ApiError::invalid_body(e.body_text()))?;
    let before_ms = check_cutoff(body.before_ms)?;
    let circle = check_circle(Circle {
        lat: body.lat,
        lon: body.lon,
        radius_m: body.radius_m,
    })?;
    Ok((circle, before_ms))
}

/// The range rules of [`parse_circle`] on an already decoded circle.
fn check_circle(c: Circle) -> Result<Circle, ApiError> {
    if !(-90.0..=90.0).contains(&c.lat) {
        return Err(ApiError::invalid_body("lat out of range"));
    }
    if !(-180.0..=180.0).contains(&c.lon) {
        return Err(ApiError::invalid_body("lon out of range"));
    }
    if !(MIN_RADIUS_M..=MAX_RADIUS_M).contains(&c.radius_m) {
        return Err(ApiError::new(
            StatusCode::BAD_REQUEST,
            "invalid_radius",
            "radius_m must be between 10 and 5000",
        ));
    }
    Ok(c)
}

/// Deletes every point of the local day `day`; returns the number removed.
pub fn delete_day(conn: &mut Connection, day: &str) -> Result<usize, StoreError> {
    let present: bool = conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM points WHERE day = ?1)",
        params![day],
        |r| r.get(0),
    )?;
    if !present {
        return Ok(0);
    }
    apply(conn, Target::Day(day))
}

/// Deletes every point inside `circle` (negative gap), all sources and days, and sets the
/// interface 5 flags on the remaining points; returns the number removed.
pub fn delete_area(conn: &mut Connection, circle: &Circle) -> Result<usize, StoreError> {
    apply(conn, Target::Area(*circle))
}

#[derive(Clone, Copy)]
enum Target<'a> {
    Day(&'a str),
    Area(Circle),
}

/// A stored point as the scan sees it.
struct Row {
    id: i64,
    device_id: String,
    ts_ms: i64,
    source: String,
    day: String,
    lat: f64,
    lon: f64,
    /// A visit point (`arrived` or `left`): never a vertex of a drawn line.
    visit: bool,
    break_before: bool,
    keep: bool,
}

/// The last remaining point of the current source sequence, whose `keep` still depends on the
/// edge to the next remaining point.
struct Pending {
    id: i64,
    day: String,
    lat: f64,
    lon: f64,
    keep: bool,
    near: bool,
}

/// The last remaining point of one local day in the current source sequence that the day can draw
/// an edge from.
struct Drawn {
    id: i64,
    day: String,
    ts_ms: i64,
    lat: f64,
    lon: f64,
    /// The first removed point of the source later than this one: its tombstone splits the day's
    /// edge to any point after it.
    removed_ms: Option<i64>,
}

/// What the scan decided; written after the scan finishes.
#[derive(Default)]
struct Plan {
    deleted: Vec<(i64, String, i64, String)>,
    set_break: Vec<i64>,
    set_keep: Vec<i64>,
    days: BTreeSet<String>,
    /// Delete-area only: the days that can draw an edge near the circle between two points that
    /// are not neighbours in source order, which [`guard_drawn_edges`] has to judge.
    guard: BTreeSet<String>,
    /// Rows the scan read.
    scanned: usize,
    /// Delete-area only: per install, the time span of each run of removed points in its source
    /// sequence (issue #270), ended by a remaining point of the install or the end of the source.
    purged: BTreeSet<(String, i64, i64)>,
}

impl Plan {
    fn finish(&mut self, pending: Option<Pending>) {
        if let Some(p) = pending
            && p.near
            && !p.keep
        {
            self.set_keep.push(p.id);
            self.days.insert(p.day);
        }
    }
}

fn apply(conn: &mut Connection, target: Target<'_>) -> Result<usize, StoreError> {
    let tx = conn.transaction()?;
    let effects = apply_tx(&tx, target, &BTreeSet::new(), None)?;
    tx.commit()?;
    Ok(effects.removed.len())
}

#[derive(Default)]
pub(crate) struct DeleteEffects {
    pub removed: Vec<crate::recovery::PointKey>,
    pub suppressed: Vec<crate::recovery::PointKey>,
    /// Area purges only: the `purged_run` rows this purge added.
    pub purged_runs: Vec<crate::recovery::PurgedRun>,
    flags: BTreeMap<crate::recovery::PointKey, crate::recovery::UndoFlag>,
}

impl DeleteEffects {
    pub(crate) fn flags(self) -> Vec<crate::recovery::UndoFlag> {
        self.flags.into_values().collect()
    }
}

/// `protected` holds keys a managed deletion must keep although they match (input accepted after
/// the authorised revision); they stay in the scan, so breaks and area flags still treat them as
/// remaining points. `before_ms` (plain hub only, issue #216): a point with `ts_ms` at or after it never
/// matches and no edge to it is judged, so a re-sent deletion leaves what was recorded since the
/// first one as it is, apart from the break after a removed point.
fn apply_tx(
    tx: &rusqlite::Transaction<'_>,
    target: Target<'_>,
    protected: &BTreeSet<PointKey>,
    before_ms: Option<i64>,
) -> Result<DeleteEffects, StoreError> {
    let plan = scan(tx, target, protected, before_ms)?;
    apply_plan(tx, target, before_ms, plan)
}

/// Writes what the scan of `target` decided.
fn apply_plan(
    tx: &rusqlite::Transaction<'_>,
    target: Target<'_>,
    before_ms: Option<i64>,
    mut plan: Plan,
) -> Result<DeleteEffects, StoreError> {
    let mut effects = DeleteEffects::default();
    {
        let mut key = tx.prepare(
            "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES (?1, ?2, ?3)
             ON CONFLICT DO NOTHING",
        )?;
        let mut del = tx.prepare("DELETE FROM points WHERE id = ?1")?;
        for (id, device_id, ts_ms, source) in &plan.deleted {
            let point_key = crate::recovery::PointKey {
                device_id: device_id.clone(),
                ts_ms: *ts_ms,
                source: source.clone(),
            };
            if key.execute(params![device_id, ts_ms, source])? == 1 {
                effects.suppressed.push(point_key.clone());
            }
            if del.execute(params![id])? == 1 {
                effects.removed.push(point_key);
            }
        }
        for id in &plan.set_break {
            capture_flag(tx, *id, true, &mut effects)?;
        }
        for id in &plan.set_keep {
            capture_flag(tx, *id, false, &mut effects)?;
        }
        let mut run = tx.prepare(
            "INSERT INTO purged_run (device_id, from_ms, to_ms) VALUES (?1, ?2, ?3)
             ON CONFLICT DO NOTHING",
        )?;
        for (device, from, to) in &plan.purged {
            if run.execute(params![device, from, to])? == 1 {
                effects.purged_runs.push(crate::recovery::PurgedRun {
                    device_id: device.clone(),
                    from_ms: *from,
                    to_ms: *to,
                });
            }
        }
    }
    if let Target::Area(c) = target {
        for day in &plan.guard {
            if guard_drawn_edges(tx, &c, day, before_ms, &mut effects)? {
                plan.days.insert(day.clone());
            }
        }
    }
    let mut changed_gap_days = BTreeSet::new();
    for key in effects.removed.iter().filter(|key| key.source == "watch") {
        super::ingest::watch_gap_successor_changed(
            tx,
            &key.device_id,
            key.ts_ms,
            &mut changed_gap_days,
        )?;
    }
    for day in changed_gap_days {
        geometry::bump_generation(tx, &day)?;
        plan.days.insert(day);
    }
    for day in &plan.days {
        geometry::clear_day(tx, day)?;
    }
    tiles::retake_bounds_batch(tx, plan.days.iter().map(String::as_str))?;
    // A new purged run breaks edges of every install and source whose end times touch or span it
    // (issue #270), on whatever local day they lie, so each such day loses its built lines,
    // summary and tiles. Such an edge has both ends within SEGMENT_GAP_MS of the run.
    let mut run_days = BTreeSet::new();
    if !effects.purged_runs.is_empty() {
        let sources: Vec<String> = tx
            .prepare("SELECT DISTINCT source FROM points")?
            .query_map([], |r| r.get(0))?
            .collect::<Result<_, _>>()?;
        let mut stmt = tx.prepare_cached(
            "SELECT DISTINCT day FROM points WHERE source = ?1 AND ts_ms >= ?2 AND ts_ms <= ?3",
        )?;
        for run in &effects.purged_runs {
            let (from, to) = (
                run.from_ms.saturating_sub(SEGMENT_GAP_MS),
                run.to_ms.saturating_add(SEGMENT_GAP_MS),
            );
            for source in &sources {
                for day in stmt.query_map(params![source, from, to], |r| r.get::<_, String>(0))? {
                    let day = day?;
                    if !plan.days.contains(&day) {
                        run_days.insert(day);
                    }
                }
            }
        }
    }
    for day in &run_days {
        geometry::clear_day(tx, day)?;
        geometry::bump_generation(tx, day)?;
    }
    plan.days.extend(run_days);
    // A day none of whose rows changed can still hold remaining points of a source on both sides
    // of a new tombstone (mixed UTC offsets near midnight); it is drawn split now, so its geometry
    // and summary go too.
    let mut keys: BTreeMap<&str, Vec<i64>> = BTreeMap::new();
    for (_, _, ts_ms, source) in &plan.deleted {
        keys.entry(source.as_str()).or_default().push(*ts_ms);
    }
    for (source, mut ts) in keys {
        ts.sort_unstable();
        for day in geometry::days_spanning(tx, source, &ts)?.difference(&plan.days) {
            geometry::clear_day(tx, day)?;
            geometry::bump_generation(tx, day)?;
        }
    }
    effects.removed.sort();
    effects.suppressed.sort();
    Ok(effects)
}

pub(crate) fn delete_day_tx(
    tx: &rusqlite::Transaction<'_>,
    day: &str,
    protected: &BTreeSet<PointKey>,
) -> Result<DeleteEffects, StoreError> {
    apply_tx(tx, Target::Day(day), protected, None)
}
pub(crate) fn delete_area_tx(
    tx: &rusqlite::Transaction<'_>,
    circle: &Circle,
    protected: &BTreeSet<PointKey>,
) -> Result<DeleteEffects, StoreError> {
    apply_tx(tx, Target::Area(*circle), protected, None)
}

/// The points [`apply`] decides from, in source-sequence order, mirroring
/// `reference.delete_area`: every point for an area; for a day only each source's points from its
/// first to its last point on that day, and the one after, which is all a day deletion can change
/// (the point after a removed run gets a break), so distant history is never read.
fn scan(
    conn: &Connection,
    target: Target<'_>,
    protected: &BTreeSet<PointKey>,
    before_ms: Option<i64>,
) -> Result<Plan, StoreError> {
    let mut scan = Scan::new(target, protected, before_ms);
    match target {
        Target::Area(_) => scan.feed_all(conn)?,
        Target::Day(day) => {
            let spans: Vec<(String, i64, i64)> = conn
                .prepare(
                    "SELECT source, min(ts_ms), max(ts_ms) FROM points WHERE day = ?1
                     GROUP BY source ORDER BY source",
                )?
                .query_map(params![day], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect::<Result<_, _>>()?;
            let mut span = conn.prepare(&format!(
                "SELECT {COLUMNS} FROM points WHERE source = ?1 AND ts_ms >= ?2 AND ts_ms <= ?3
                 ORDER BY ts_ms, device_id"
            ))?;
            let mut next = conn.prepare(&format!(
                "SELECT {COLUMNS} FROM points WHERE source = ?1 AND ts_ms > ?2
                 ORDER BY ts_ms, device_id LIMIT 1"
            ))?;
            for (source, first, last) in &spans {
                let mut rows = span.query(params![source, first, last])?;
                while let Some(r) = rows.next()? {
                    scan.feed(Row::from_sql(r)?);
                }
                let mut rows = next.query(params![source, last])?;
                if let Some(r) = rows.next()? {
                    scan.feed(Row::from_sql(r)?);
                }
            }
        }
    }
    Ok(scan.into_plan())
}

const COLUMNS: &str =
    "id, device_id, ts_ms, source, day, lat, lon, event IS NOT NULL, break_before, keep";

impl Row {
    fn from_sql(r: &rusqlite::Row<'_>) -> rusqlite::Result<Self> {
        Ok(Self {
            id: r.get(0)?,
            device_id: r.get(1)?,
            ts_ms: r.get(2)?,
            source: r.get(3)?,
            day: r.get(4)?,
            lat: r.get(5)?,
            lon: r.get(6)?,
            visit: r.get(7)?,
            break_before: r.get(8)?,
            keep: r.get(9)?,
        })
    }
}

/// An area scan of one snapshot, read outside the store lock, with what tells whether the history
/// it was read from still stands once the deletion holds the lock.
struct AreaRead {
    plan: Plan,
    /// The highest row id: a point stored later has a higher one, as long as nothing was removed.
    newest: i64,
    /// The points ever removed (`tile_summary_state`, kept by a trigger).
    removals: i64,
}

impl AreaRead {
    /// Reads the plan for `circle`; `conn` must be in one read transaction.
    fn new(conn: &Connection, circle: Circle, before_ms: Option<i64>) -> Result<Self, StoreError> {
        Ok(Self {
            newest: conn.query_row("SELECT coalesce(max(id), 0) FROM points", [], |r| r.get(0))?,
            removals: removals(conn)?,
            plan: scan(conn, Target::Area(circle), &BTreeSet::new(), before_ms)?,
        })
    }

    /// Whether the plan also holds for the history `conn` (the deletion's transaction) sees: no
    /// point was removed since, and each point stored since lies outside the circle with edges
    /// that need no flag the plan does not set, between points the plan decided nothing about
    /// that the new point could undo (see [`Scan::feed_added`]). The days of those points are
    /// judged again as drawn.
    fn still_holds(
        &mut self,
        conn: &Connection,
        circle: Circle,
        before_ms: Option<i64>,
    ) -> Result<bool, StoreError> {
        if removals(conn)? != self.removals {
            return Ok(false);
        }
        let none = BTreeSet::new();
        let mut added = Scan::new(Target::Area(circle), &none, before_ms);
        let (days, disturbed) = added.feed_added(conn, self.newest, &self.plan)?;
        if disturbed {
            return Ok(false);
        }
        let added = added.into_plan();
        let unplanned = |ids: &[i64], planned: &[i64]| ids.iter().any(|id| !planned.contains(id));
        if added.deleted.iter().any(|(id, ..)| *id > self.newest)
            || unplanned(&added.set_break, &self.plan.set_break)
            || unplanned(&added.set_keep, &self.plan.set_keep)
        {
            return Ok(false);
        }
        self.plan.guard.extend(days);
        Ok(true)
    }
}

/// The number of points ever removed from the store.
fn removals(conn: &Connection) -> Result<i64, StoreError> {
    Ok(conn.query_row(
        "SELECT deletions FROM tile_summary_state WHERE id = 1",
        [],
        |r| r.get(0),
    )?)
}

/// The state of one [`scan`]: rows arrive grouped by source, each source in (timestamp, device)
/// order.
struct Scan<'a> {
    target: Target<'a>,
    /// Matching keys that are kept (managed deletion: input accepted after the authorisation).
    protected: &'a BTreeSet<PointKey>,
    /// Only points before this instant match (a re-sent deletion).
    before_ms: Option<i64>,
    plan: Plan,
    source: Option<String>,
    pending: Option<Pending>,
    removed_before: bool,
    /// The open purged run of each install in the current source: `(from, to)`. A run ends at
    /// the source's next kept point (any install) and before a removed point more than
    /// `SEGMENT_GAP_MS` after its last one.
    runs: BTreeMap<String, (i64, i64)>,
    /// Delete-area only: the last drawable point of each local day within `SEGMENT_GAP_MS`.
    drawn: Vec<Drawn>,
}

impl<'a> Scan<'a> {
    fn new(target: Target<'a>, protected: &'a BTreeSet<PointKey>, before_ms: Option<i64>) -> Self {
        Self {
            target,
            protected,
            before_ms,
            plan: Plan::default(),
            source: None,
            pending: None,
            removed_before: false,
            runs: BTreeMap::new(),
            drawn: Vec::new(),
        }
    }

    /// Ends the current sequence: the next point fed has no neighbour before it.
    fn restart(&mut self) {
        self.close_runs();
        self.plan.finish(self.pending.take());
        self.removed_before = false;
        self.source = None;
        self.drawn.clear();
    }

    /// Ends every open run (at the end of a source).
    fn close_runs(&mut self) {
        for (device, (from, to)) in std::mem::take(&mut self.runs) {
            self.plan.purged.insert((device, from, to));
        }
    }

    /// Feeds every stored point.
    fn feed_all(&mut self, conn: &Connection) -> Result<(), StoreError> {
        let mut stmt = conn.prepare(&format!(
            "SELECT {COLUMNS} FROM points ORDER BY source, ts_ms, device_id"
        ))?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            self.feed(Row::from_sql(r)?);
        }
        Ok(())
    }

    /// Feeds each point stored after row `newest` between its two neighbours in its source, every
    /// such triple as a sequence of its own; returns the local days of those points, and whether
    /// one of them disturbs what `decided` (the plan read up to `newest`) rests on.
    ///
    /// A new point disturbs the plan when an older neighbour of it is removed (the edge to the
    /// next kept point beyond the removed run is not in the triple, and a point inside a run
    /// splits its purged interval), holds a planned `keep` (the edge that earned it may be gone),
    /// or follows it with a planned break (the crossing edge may be gone). Each would leave a
    /// permanent flag or interval that a fresh scan does not make, or miss one that it does. A
    /// run of new points reaches its older neighbours at its two ends.
    fn feed_added(
        &mut self,
        conn: &Connection,
        newest: i64,
        decided: &Plan,
    ) -> Result<(BTreeSet<String>, bool), StoreError> {
        let added: Vec<Row> = conn
            .prepare(&format!("SELECT {COLUMNS} FROM points WHERE id > ?1"))?
            .query_map([newest], Row::from_sql)?
            .collect::<Result<_, _>>()?;
        let mut before = conn.prepare(&format!(
            "SELECT {COLUMNS} FROM points
             WHERE source = ?1 AND ts_ms <= ?2 AND (ts_ms < ?2 OR device_id < ?3)
             ORDER BY ts_ms DESC, device_id DESC LIMIT 1"
        ))?;
        let mut after = conn.prepare(&format!(
            "SELECT {COLUMNS} FROM points
             WHERE source = ?1 AND ts_ms >= ?2 AND (ts_ms > ?2 OR device_id > ?3)
             ORDER BY ts_ms, device_id LIMIT 1"
        ))?;
        let removed: BTreeSet<i64> = decided.deleted.iter().map(|(id, ..)| *id).collect();
        let breaks: BTreeSet<i64> = decided.set_break.iter().copied().collect();
        let keeps: BTreeSet<i64> = decided.set_keep.iter().copied().collect();
        let held =
            |row: &Row| row.id <= newest && (removed.contains(&row.id) || keeps.contains(&row.id));
        let mut days = BTreeSet::new();
        for row in added {
            let previous = before
                .query_row(params![row.source, row.ts_ms, row.device_id], Row::from_sql)
                .optional()?;
            let next = after
                .query_row(params![row.source, row.ts_ms, row.device_id], Row::from_sql)
                .optional()?;
            if previous.as_ref().is_some_and(held)
                || next
                    .as_ref()
                    .is_some_and(|n| held(n) || breaks.contains(&n.id))
            {
                return Ok((days, true));
            }
            days.insert(row.day.clone());
            for row in previous.into_iter().chain([row]).chain(next) {
                self.feed(row);
            }
            self.restart();
        }
        Ok((days, false))
    }

    fn is_protected(protected: &BTreeSet<PointKey>, row: &Row) -> bool {
        !protected.is_empty()
            && protected.contains(&PointKey {
                device_id: row.device_id.clone(),
                ts_ms: row.ts_ms,
                source: row.source.clone(),
            })
    }

    fn into_plan(mut self) -> Plan {
        self.restart();
        self.plan
    }

    fn feed(&mut self, row: Row) {
        self.plan.scanned += 1;
        if self.source.as_deref() != Some(row.source.as_str()) {
            self.restart();
            self.source = Some(row.source.clone());
        }
        let plan = &mut self.plan;
        let here = (row.lat, row.lon);
        // Points arrive in time order, so an edge whose later end is before the cutoff has both
        // ends before it.
        let covered = self.before_ms.is_none_or(|before| row.ts_ms < before);
        let removed = match self.target {
            Target::Day(day) => row.day == day,
            Target::Area(c) => c.edge_gap(here, here) < 0.0,
        } && covered
            && !Self::is_protected(self.protected, &row);
        if removed {
            if matches!(self.target, Target::Area(_)) {
                // A run never joins two removed points more than SEGMENT_GAP_MS apart.
                match self.runs.get_mut(&row.device_id) {
                    Some(run) if row.ts_ms - run.1 <= SEGMENT_GAP_MS => run.1 = row.ts_ms,
                    Some(run) => {
                        let (from, to) = std::mem::replace(run, (row.ts_ms, row.ts_ms));
                        plan.purged.insert((row.device_id.clone(), from, to));
                    }
                    None => {
                        self.runs
                            .insert(row.device_id.clone(), (row.ts_ms, row.ts_ms));
                    }
                }
            }
            for last in &mut self.drawn {
                if last.removed_ms.is_none() && last.ts_ms < row.ts_ms {
                    last.removed_ms = Some(row.ts_ms);
                }
            }
            plan.days.insert(row.day);
            plan.deleted
                .push((row.id, row.device_id, row.ts_ms, row.source));
            self.removed_before = true;
            return;
        }
        // A kept point of the source, of any install, ends every open run of the source.
        for (device, (from, to)) in std::mem::take(&mut self.runs) {
            plan.purged.insert((device, from, to));
        }
        let mut brk = self.removed_before;
        let mut near = false;
        if let Target::Area(c) = self.target
            && covered
        {
            if !row.visit {
                self.drawn
                    .retain(|last| row.ts_ms - last.ts_ms <= SEGMENT_GAP_MS);
                let here = Drawn {
                    id: row.id,
                    day: row.day.clone(),
                    ts_ms: row.ts_ms,
                    lat: row.lat,
                    lon: row.lon,
                    removed_ms: None,
                };
                if let Some(last) = self.drawn.iter_mut().find(|last| last.day == row.day) {
                    // The edge from the point just before in the source is judged below.
                    let judged = self.pending.as_ref().is_some_and(|p| p.id == last.id);
                    let split = last.removed_ms.is_some_and(|removed| removed < row.ts_ms);
                    if !judged
                        && !split
                        && c.edge_gap((last.lat, last.lon), (here.lat, here.lon)) <= KEEP_MARGIN_M
                    {
                        plan.guard.insert(row.day.clone());
                    }
                    *last = here;
                } else {
                    self.drawn.push(here);
                }
            }
            near = c.edge_gap(here, here) <= KEEP_MARGIN_M;
            if let Some(prev) = self.pending.as_mut() {
                let gap = c.edge_gap((prev.lat, prev.lon), here);
                brk |= gap < 0.0;
                if gap <= KEEP_MARGIN_M {
                    near = true;
                    prev.near = true;
                }
            }
        }
        plan.finish(self.pending.take());
        if brk && !row.break_before {
            plan.set_break.push(row.id);
            plan.days.insert(row.day.clone());
        }
        self.removed_before = false;
        self.pending = Some(Pending {
            id: row.id,
            day: row.day,
            lat: row.lat,
            lon: row.lon,
            keep: row.keep,
            near,
        });
    }
}

// Capture the original and final flags across both the raw and drawn-edge passes.
fn capture_flag(
    conn: &Connection,
    id: i64,
    is_break: bool,
    effects: &mut DeleteEffects,
) -> Result<(), StoreError> {
    let sql = if is_break {
        "UPDATE points SET break_before = 1 WHERE id = ?1 AND break_before = 0 RETURNING device_id, ts_ms, source, break_before, keep"
    } else {
        "UPDATE points SET keep = 1 WHERE id = ?1 AND keep = 0 RETURNING device_id, ts_ms, source, break_before, keep"
    };
    let row = conn
        .prepare_cached(sql)?
        .query_row(params![id], |r| {
            Ok((
                crate::recovery::PointKey {
                    device_id: r.get(0)?,
                    ts_ms: r.get(1)?,
                    source: r.get(2)?,
                },
                r.get::<_, bool>(3)?,
                r.get::<_, bool>(4)?,
            ))
        })
        .optional()?;
    if let Some((key, new_break, new_keep)) = row {
        let flag = effects
            .flags
            .entry(key.clone())
            .or_insert_with(|| crate::recovery::UndoFlag {
                device_id: key.device_id,
                ts_ms: key.ts_ms,
                source: key.source,
                old_break: if is_break { false } else { new_break },
                old_keep: if is_break { new_keep } else { false },
                new_break,
                new_keep,
            });
        flag.new_break = new_break;
        flag.new_keep = new_keep;
    }
    Ok(())
}

/// Applies the delete-area break and `keep` rule to every edge `day` can draw, after this
/// deletion's rows and tombstones are written: each pair of consecutive points of one source on
/// the day (visit points skipped, hidden points included) that no stored break, tombstone or
/// 600 s gap keeps apart. An edge that enters the circle breaks before its later point and one
/// within `KEEP_MARGIN_M` keeps both ends. Such a pair need not be neighbours in source order
/// (another local day's point can lie between them with mixed UTC offsets), nor drawn joined yet
/// (a point of another source between them is displayed until an import undo removes it).
/// An edge whose later point is at or after `before_ms` is left alone, as in the scan.
/// Returns whether any flag changed.
fn guard_drawn_edges(
    conn: &Connection,
    c: &Circle,
    day: &str,
    before_ms: Option<i64>,
    effects: &mut DeleteEffects,
) -> Result<bool, StoreError> {
    let (ids, points): (Vec<i64>, Vec<_>) = geometry::day_points_with_ids(conn, day)?
        .into_iter()
        .unzip();
    let gaps = DeletedGaps::for_points(conn, &points)?;
    let mut set_break = BTreeSet::new();
    let mut set_keep = BTreeSet::new();
    let mut last: Vec<(Source, usize)> = Vec::new();
    for (j, b) in points.iter().enumerate() {
        if b.event.is_some() {
            continue;
        }
        let prev = last.iter_mut().find(|(s, _)| *s == b.source);
        let i = match prev {
            Some((_, i)) => std::mem::replace(i, j),
            None => {
                last.push((b.source, j));
                continue;
            }
        };
        let a = &points[i];
        if b.break_before
            || before_ms.is_some_and(|before| b.ts_ms >= before)
            || b.ts_ms - a.ts_ms > SEGMENT_GAP_MS
            || gaps.between(b.source, a.ts_ms, b.ts_ms)
            || gaps.purged_between(a, b)
        {
            continue;
        }
        let gap = c.edge_gap((a.lat, a.lon), (b.lat, b.lon));
        if gap < 0.0 {
            set_break.insert(ids[j]);
        } else if gap <= KEEP_MARGIN_M {
            for (p, id) in [(a, ids[i]), (b, ids[j])] {
                if !p.keep {
                    set_keep.insert(id);
                }
            }
        }
    }
    for id in &set_break {
        capture_flag(conn, *id, true, effects)?;
    }
    for id in &set_keep {
        capture_flag(conn, *id, false, effects)?;
    }
    Ok(!set_break.is_empty() || !set_keep.is_empty())
}

#[cfg(test)]
#[path = "delete_tests.rs"]
mod delete_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::geo::EARTH_RADIUS_M;
    use crate::geo::day::{cached_lines, rebuild_day};
    use crate::store::Store;
    use crate::store::points::{NewPoint, Source, insert_point};

    /// A line touching the rim within this distance (coordinate rounding) does not enter it.
    const RIM_TOLERANCE_M: f64 = 0.1;
    /// 2026-06-14T23:30:00Z: an hour of UTC offset either way moves a fix to another local day.
    const T0: i64 = 1_781_479_800_000;
    const LAT0: f64 = 50.0;
    const LON0: f64 = 10.0;

    /// (lat, lon) of local metres east and north of (`LAT0`, `LON0`).
    fn at_m(x: f64, y: f64) -> (f64, f64) {
        (
            LAT0 + (y / EARTH_RADIUS_M).to_degrees(),
            LON0 + (x / (EARTH_RADIUS_M * LAT0.to_radians().cos())).to_degrees(),
        )
    }

    fn fix(source: Source, ts_ms: i64, offset_min: i32, (lat, lon): (f64, f64)) -> NewPoint {
        NewPoint {
            device_id: if source.is_import() { "import" } else { "d" }.into(),
            ts_ms,
            utc_offset_min: offset_min,
            lat,
            lon,
            altitude: None,
            horizontal_accuracy: 5.0,
            speed: 3.0,
            course: -1.0,
            source,
            event: None,
            synthetic: false,
            break_before: false,
            keep: false,
            import_run: None,
        }
    }

    fn circle_m(x: f64, y: f64, radius_m: f64) -> Circle {
        let (lat, lon) = at_m(x, y);
        Circle { lat, lon, radius_m }
    }

    struct TempStore {
        store: Store,
        dir: std::path::PathBuf,
    }

    impl TempStore {
        fn new(tag: &str) -> Self {
            let dir =
                std::env::temp_dir().join(format!("trackex-delete-{tag}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            let store = Store::open(&dir.join("hub.sqlite")).unwrap();
            // Durability is beside the point here and syncing every write makes the trials slow.
            store
                .conn()
                .pragma_update(None, "synchronous", "OFF")
                .unwrap();
            Self { store, dir }
        }

        fn days(&self) -> Vec<String> {
            let mut stmt = self
                .store
                .conn()
                .prepare("SELECT DISTINCT day FROM points ORDER BY day")
                .unwrap();
            stmt.query_map([], |r| r.get(0))
                .unwrap()
                .map(Result::unwrap)
                .collect()
        }

        /// Builds every day's geometry, as a warm hub holds it before a deletion.
        fn warm(&self) {
            for day in self.days() {
                rebuild_day(self.store.conn(), &day).unwrap();
            }
        }

        /// No chord of any day at any level enters `c`: first as cached after the deletion, then
        /// rebuilt from the stored points.
        fn assert_clear(&self, c: &Circle, what: &str) {
            for rebuilt in [false, true] {
                for day in self.days() {
                    if rebuilt {
                        rebuild_day(self.store.conn(), &day).unwrap();
                    }
                    for level in 0..4u8 {
                        let (lines, _) = cached_lines(self.store.conn(), &day, level).unwrap();
                        for line in lines {
                            for w in line.coordinates.windows(2) {
                                let gap = c.edge_gap((w[0][1], w[0][0]), (w[1][1], w[1][0]));
                                assert!(
                                    gap > -RIM_TOLERANCE_M,
                                    "{what}: {day} level {level} (rebuilt {rebuilt}) enters by {gap} m"
                                );
                            }
                        }
                    }
                }
            }
        }
    }

    impl Drop for TempStore {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }

    /// `(ts_ms, break_before, keep)` of every point, in time order.
    fn flags(t: &TempStore) -> Vec<(i64, bool, bool)> {
        t.store
            .conn()
            .prepare("SELECT ts_ms, break_before, keep FROM points ORDER BY ts_ms, device_id")
            .unwrap()
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    }

    /// A deletion sent again with a cutoff judges only what was recorded before it: an older edge
    /// across the circle breaks, a later route through the circle keeps its edges and flags.
    #[test]
    fn a_cutoff_leaves_the_edges_of_later_points() {
        let mut t = TempStore::new("cutoff-edges");
        let c = circle_m(0.0, 0.0, 100.0);
        let hour = 3_600_000;
        for (ts, x) in [
            (0, -300.0),
            (10_000, 300.0),
            (hour, -300.0),
            (hour + 10_000, 0.0),
            (hour + 20_000, 300.0),
        ] {
            insert_point(
                t.store.conn(),
                &fix(Source::Phone, T0 + ts, 0, at_m(x, 0.0)),
            )
            .unwrap();
        }
        // On the later route's day another day's fix lies between two of its points in source
        // order, so the drawn edge between them is judged apart: it stays as well.
        insert_point(
            t.store.conn(),
            &fix(Source::Phone, T0 + hour + 15_000, -60, at_m(0.0, 500.0)),
        )
        .unwrap();
        let tx = t.store.conn_mut().transaction().unwrap();
        let effects = apply_tx(&tx, Target::Area(c), &BTreeSet::new(), Some(T0 + hour)).unwrap();
        tx.commit().unwrap();
        assert!(effects.removed.is_empty());
        let later = |ts: i64| (T0 + hour + ts, false, false);
        assert_eq!(
            flags(&t),
            [
                (T0, false, true),
                (T0 + 10_000, true, true),
                later(0),
                later(10_000),
                later(15_000),
                later(20_000),
            ]
        );
    }

    /// A plan read outside the store lock is used only while it still says what a new read would:
    /// not after a removal, nor after a point arrived inside the circle or with an edge across it.
    #[test]
    fn an_area_read_holds_only_while_nothing_it_decides_has_changed() {
        let c = circle_m(0.0, 0.0, 100.0);
        for (case, late, removed, holds) in [
            ("nothing", None, None, true),
            ("far away", Some((40_000, 5_000.0)), None, true),
            ("inside the circle", Some((40_000, 0.0)), None, false),
            ("an edge across it", Some((40_000, -300.0)), None, false),
            // Its edge to the next kept point passes the removed one, so it needs its own `keep`
            // and the first point no longer does.
            ("beside a removed point", Some((5_000, -400.0)), None, false),
            ("a removal", None, Some(30_000), false),
        ] {
            let t = TempStore::new("area-read");
            let conn = t.store.conn();
            for (ts, x) in [(0, -400.0), (10_000, 0.0), (20_000, 400.0), (30_000, 800.0)] {
                insert_point(conn, &fix(Source::Phone, T0 + ts, 0, at_m(x, 0.0))).unwrap();
            }
            let mut read = AreaRead::new(conn, c, None).unwrap();
            assert_eq!(read.plan.deleted.len(), 1);
            if let Some((ts, x)) = late {
                insert_point(conn, &fix(Source::Phone, T0 + ts, 0, at_m(x, 0.0))).unwrap();
            }
            if let Some(ts) = removed {
                conn.execute("DELETE FROM points WHERE ts_ms = ?1", [T0 + ts])
                    .unwrap();
            }
            assert_eq!(read.still_holds(conn, c, None).unwrap(), holds, "{case}");
        }
    }

    /// Issue #113: a fix on another local day (UTC offset +01:00) lies between two same-day fixes
    /// in source order, so the scan checks only the edges to it; the day still joins the two
    /// outer fixes, straight through the circle.
    #[test]
    fn delete_area_breaks_a_same_day_edge_split_by_another_days_fix() {
        let mut t = TempStore::new("offset-edge");
        let c = circle_m(0.0, 0.0, 100.0);
        for p in [
            fix(Source::Phone, T0, 0, at_m(-300.0, 0.0)),
            fix(Source::Phone, T0 + 10_000, 60, at_m(0.0, 500.0)),
            fix(Source::Phone, T0 + 20_000, 0, at_m(300.0, 0.0)),
        ] {
            insert_point(t.store.conn(), &p).unwrap();
        }
        assert_eq!(t.days(), ["2026-06-14", "2026-06-15"]);
        t.warm();
        assert_eq!(delete_area(t.store.conn_mut(), &c).unwrap(), 0);
        t.assert_clear(&c, "mixed offsets");
    }

    /// An area purge must record its own break on a same-day edge that a Watch privacy gap only
    /// derives a break for: a late fix after the gap takes the derived break over, and its edge
    /// to the old endpoint would then cross the purged circle.
    #[test]
    fn delete_area_stores_a_break_a_watch_gap_only_derives() {
        let mut t = TempStore::new("watch-gap-edge");
        let c = circle_m(0.0, 0.0, 100.0);
        for p in [
            fix(Source::Watch, T0, 0, at_m(-300.0, 0.0)),
            fix(Source::Watch, T0 + 10_000, 60, at_m(0.0, 500.0)),
            fix(Source::Watch, T0 + 20_000, 0, at_m(300.0, 0.0)),
        ] {
            insert_point(t.store.conn(), &p).unwrap();
        }
        t.store
            .conn()
            .execute(
                "INSERT INTO watch_privacy_gap (device_id, t_ms) VALUES ('d', ?1)",
                params![T0 + 5_000],
            )
            .unwrap();
        t.warm();
        assert_eq!(delete_area(t.store.conn_mut(), &c).unwrap(), 0);
        t.assert_clear(&c, "after the purge");
        // A late same-day fix after the gap, beside the first one.
        let late = fix(Source::Watch, T0 + 15_000, 0, at_m(-300.0, 10.0));
        insert_point(t.store.conn(), &late).unwrap();
        t.assert_clear(&c, "after a late fix");
    }

    /// Issue #270: two late fixes that both lie outside the purged circle must not be joined
    /// across it. The hub keeps no circle, only the time span of each removed run per install, and
    /// breaks every edge of that install whose end times touch or span one, whenever the fixes
    /// arrive: here Watch fixes inside a purged Watch run (the tombstones lie outside the pair),
    /// and Watch fixes either side of a purged phone run of the same install (another source's
    /// tombstones never break a Watch edge).
    #[test]
    fn delete_area_breaks_late_fixes_outside_the_circle_across_a_purged_run() {
        for (case, purged, at) in [
            ("inside-run", Source::Watch, [11_000, 11_500]),
            ("other-source", Source::Phone, [5_000, 15_000]),
        ] {
            let mut t = TempStore::new(&format!("purged-run-{case}"));
            let c = circle_m(0.0, 0.0, 100.0);
            for p in [
                fix(purged, T0, 0, at_m(-300.0, 0.0)),
                fix(purged, T0 + 10_000, 0, at_m(-20.0, 0.0)),
                fix(purged, T0 + 12_000, 0, at_m(20.0, 0.0)),
                fix(purged, T0 + 20_000, 0, at_m(300.0, 0.0)),
            ] {
                insert_point(t.store.conn(), &p).unwrap();
            }
            t.warm();
            assert_eq!(delete_area(t.store.conn_mut(), &c).unwrap(), 2, "{case}");
            t.assert_clear(&c, &format!("{case}: after the purge"));
            let late = [
                fix(Source::Watch, T0 + at[0], 0, at_m(-150.0, 0.0)),
                fix(Source::Watch, T0 + at[1], 0, at_m(150.0, 0.0)),
            ];
            assert_eq!(
                crate::api::ingest::store_batch(t.store.conn_mut(), &late).unwrap(),
                2
            );
            t.assert_clear(&c, &format!("{case}: after two late fixes"));
            // The runs hold times only, and split another install's edge that spans one; an
            // edge of another install inside a run stays.
            let other = |p: &NewPoint| NewPoint {
                device_id: "other".into(),
                ..p.clone()
            };
            let gaps = DeletedGaps::for_points(t.store.conn(), &late).unwrap();
            assert!(gaps.purged_between(&late[0], &late[1]), "{case}");
            assert_eq!(
                gaps.purged_between(&other(&late[0]), &other(&late[1])),
                case == "other-source",
                "{case}"
            );
            let runs: Vec<(String, i64, i64)> = t
                .store
                .conn()
                .prepare("SELECT * FROM purged_run")
                .unwrap()
                .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
                .unwrap()
                .map(Result::unwrap)
                .collect();
            assert_eq!(runs, [("d".to_owned(), T0 + 10_000, T0 + 12_000)], "{case}");
        }
    }

    /// A phone logging for hours inside the circle leaves one hours-long run; a Watch-only route
    /// of another install recorded elsewhere inside that window stays whole, since none of its
    /// edges reaches a boundary of the run.
    #[test]
    fn a_long_purged_run_keeps_another_installs_route_inside_it() {
        let mut t = TempStore::new("purged-run-long");
        let c = circle_m(0.0, 0.0, 100.0);
        for k in 0..=36 {
            insert_point(
                t.store.conn(),
                &fix(Source::Phone, T0 + k * 300_000, 0, at_m(0.0, 0.0)),
            )
            .unwrap();
        }
        let watch: Vec<NewPoint> = (0..20)
            .map(|k| NewPoint {
                device_id: "w".into(),
                ..fix(
                    Source::Watch,
                    T0 + 3_600_000 + k * 10_000,
                    0,
                    at_m(5_000.0 + k as f64 * 20.0, 0.0),
                )
            })
            .collect();
        for p in &watch {
            insert_point(t.store.conn(), p).unwrap();
        }
        assert_eq!(delete_area(t.store.conn_mut(), &c).unwrap(), 37);
        assert_eq!(purged_runs(&t), [("d".to_owned(), T0, T0 + 36 * 300_000)]);
        let gaps = DeletedGaps::for_points(t.store.conn(), &watch).unwrap();
        let shown: Vec<usize> = (0..watch.len()).collect();
        assert_eq!(
            crate::geo::segments::segments(&watch, &shown, &gaps).len(),
            1
        );
    }

    /// Another install's edge breaks only where it holds a boundary of a purged run: one that
    /// spans a short run, starts before it and ends inside, or starts inside and ends after. One
    /// that lies inside the run stays, while the run's own install breaks there as before.
    #[test]
    fn another_installs_edge_breaks_only_across_a_run_boundary() {
        let mut t = TempStore::new("purged-run-boundary");
        let c = circle_m(0.0, 0.0, 100.0);
        for p in [
            fix(Source::Phone, T0, 0, at_m(-300.0, 0.0)),
            fix(Source::Phone, T0 + 10_000, 0, at_m(-20.0, 0.0)),
            fix(Source::Phone, T0 + 12_000, 0, at_m(20.0, 0.0)),
            fix(Source::Phone, T0 + 20_000, 0, at_m(300.0, 0.0)),
        ] {
            insert_point(t.store.conn(), &p).unwrap();
        }
        assert_eq!(delete_area(t.store.conn_mut(), &c).unwrap(), 2);
        assert_eq!(
            purged_runs(&t),
            [("d".to_owned(), T0 + 10_000, T0 + 12_000)]
        );
        let at = |device: &str, ts: i64| NewPoint {
            device_id: device.into(),
            ..fix(Source::Watch, T0 + ts, 0, at_m(-150.0, 0.0))
        };
        for (case, device, from, to, broken) in [
            ("spans", "w", 5_000, 15_000, true),
            ("ends-inside", "w", 5_000, 11_000, true),
            ("starts-inside", "w", 11_000, 15_000, true),
            ("inside", "w", 10_500, 11_500, false),
            ("own-install-inside", "d", 10_500, 11_500, true),
        ] {
            let edge = [at(device, from), at(device, to)];
            let gaps = DeletedGaps::for_points(t.store.conn(), &edge).unwrap();
            assert_eq!(gaps.purged_between(&edge[0], &edge[1]), broken, "{case}");
        }
    }

    fn purged_runs(t: &TempStore) -> Vec<(String, i64, i64)> {
        t.store
            .conn()
            .prepare("SELECT * FROM purged_run ORDER BY from_ms, device_id")
            .unwrap()
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    }

    fn from_device(device: &str, p: NewPoint) -> NewPoint {
        NewPoint {
            device_id: device.into(),
            ..p
        }
    }

    const DAY_MS: i64 = 86_400_000;

    /// A purged run is contiguous within its source: it ends at the first kept point of that
    /// source (here another install's phone fix) and never joins two removed points more than
    /// 600 s apart, so two removed fixes months apart are two one-point runs.
    #[test]
    fn delete_area_purged_runs_end_at_kept_points_and_long_gaps() {
        let mut t = TempStore::new("purged-run-contiguous");
        let c = circle_m(0.0, 0.0, 100.0);
        let late = T0 + 90 * DAY_MS;
        for p in [
            fix(Source::Phone, T0, 0, at_m(-300.0, 0.0)),
            fix(Source::Phone, T0 + 10_000, 0, at_m(0.0, 0.0)),
            from_device("e", fix(Source::Phone, T0 + 15_000, 0, at_m(300.0, 0.0))),
            fix(Source::Phone, T0 + 20_000, 0, at_m(10.0, 0.0)),
            fix(Source::Phone, T0 + 30_000, 0, at_m(0.0, 10.0)),
            fix(Source::Phone, T0 + 631_000, 0, at_m(0.0, -10.0)),
            fix(Source::Phone, late, 0, at_m(5.0, 5.0)),
            fix(Source::Phone, late + 10_000, 0, at_m(300.0, 0.0)),
        ] {
            insert_point(t.store.conn(), &p).unwrap();
        }
        assert_eq!(delete_area(t.store.conn_mut(), &c).unwrap(), 5);
        let d = |from, to| ("d".to_owned(), from, to);
        assert_eq!(
            purged_runs(&t),
            [
                d(T0 + 10_000, T0 + 10_000),
                d(T0 + 20_000, T0 + 30_000),
                d(T0 + 631_000, T0 + 631_000),
                d(late, late),
            ]
        );
    }

    /// Rows an earlier integrate build wrote (one run per install from the first removed point to
    /// the last before a kept point of the install, however far apart) are split by migration 18
    /// along the tombstones still stored, under the same rule as a new purge.
    #[test]
    fn migration_splits_purged_runs_an_earlier_build_wrote() {
        let t = TempStore::new("purged-run-migrate");
        let conn = t.store.conn();
        let late = T0 + 90 * DAY_MS;
        for p in [
            fix(Source::Phone, T0, 0, at_m(-300.0, 0.0)),
            from_device("e", fix(Source::Phone, T0 + 15_000, 0, at_m(300.0, 0.0))),
            fix(Source::Phone, late + 10_000, 0, at_m(300.0, 0.0)),
        ] {
            insert_point(conn, &p).unwrap();
        }
        for ts in [10_000, 20_000, 30_000, 631_000] {
            conn.execute(
                "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES ('d', ?1, 'phone')",
                params![T0 + ts],
            )
            .unwrap();
        }
        conn.execute(
            "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES ('d', ?1, 'phone')",
            params![late],
        )
        .unwrap();
        for (device, from, to) in [
            ("d", T0 + 10_000, late),
            ("x", T0, T0 + 60_000),
            ("y", T0, T0 + DAY_MS),
        ] {
            conn.execute(
                "INSERT INTO purged_run (device_id, from_ms, to_ms) VALUES (?1, ?2, ?3)",
                params![device, from, to],
            )
            .unwrap();
        }
        conn.execute_batch(crate::store::migrations::MIGRATIONS[17])
            .unwrap();
        let d = |device: &str, from, to| (device.to_owned(), from, to);
        assert_eq!(
            purged_runs(&t),
            [
                d("x", T0, T0 + 60_000),
                d("d", T0 + 10_000, T0 + 10_000),
                d("d", T0 + 20_000, T0 + 30_000),
                d("d", T0 + 631_000, T0 + 631_000),
                d("d", late, late),
            ],
            "a row without tombstones stays only when no longer than the gap rule allows"
        );
    }

    /// A route months away from a purge stays whole: two removed phone fixes months apart with no
    /// phone fix between them are two short runs, so a Watch route of the same install between
    /// them is not split.
    #[test]
    fn delete_area_leaves_a_route_months_inside_two_removed_fixes_whole() {
        let mut t = TempStore::new("purged-run-far");
        let c = circle_m(0.0, 0.0, 100.0);
        let late = T0 + 90 * DAY_MS;
        for p in [
            fix(Source::Phone, T0 - 10_000, 0, at_m(-300.0, 0.0)),
            fix(Source::Phone, T0, 0, at_m(0.0, 0.0)),
            fix(Source::Phone, late, 0, at_m(0.0, 0.0)),
            fix(Source::Phone, late + 10_000, 0, at_m(300.0, 0.0)),
        ] {
            insert_point(t.store.conn(), &p).unwrap();
        }
        let mid = T0 + 45 * DAY_MS;
        let route: Vec<NewPoint> = (0..5)
            .map(|k| {
                fix(
                    Source::Watch,
                    mid + k * 10_000,
                    0,
                    at_m(5_000.0 + k as f64 * 30.0, 0.0),
                )
            })
            .collect();
        for p in &route {
            insert_point(t.store.conn(), p).unwrap();
        }
        assert_eq!(delete_area(t.store.conn_mut(), &c).unwrap(), 2);
        let day = crate::store::points::day_key(mid, 0);
        let points = geometry::day_points(t.store.conn(), &day).unwrap();
        let gaps = DeletedGaps::for_points(t.store.conn(), &points).unwrap();
        let shown = crate::geo::segments::displayed(&points);
        assert_eq!(
            crate::geo::segments::segments(&points, &shown, &gaps).len(),
            1,
            "the Watch route was split"
        );
    }

    /// A Watch edge across the area during the purged window is broken although the removed
    /// points were the phone's (another install): the time window is the private thing.
    #[test]
    fn delete_area_breaks_a_late_watch_edge_across_a_purged_phone_window() {
        let mut t = TempStore::new("purged-run-watch");
        let c = circle_m(0.0, 0.0, 100.0);
        // The phone's kept fixes lie over 120 s from the Watch fixes, so they hide none of them.
        for p in [
            fix(Source::Phone, T0 - 400_000, 0, at_m(-300.0, 0.0)),
            fix(Source::Phone, T0, 0, at_m(0.0, 0.0)),
            fix(Source::Phone, T0 + 400_000, 0, at_m(300.0, 0.0)),
        ] {
            insert_point(t.store.conn(), &p).unwrap();
        }
        t.warm();
        assert_eq!(delete_area(t.store.conn_mut(), &c).unwrap(), 1);
        let late = [
            from_device("w", fix(Source::Watch, T0 - 190_000, 0, at_m(-150.0, 0.0))),
            from_device("w", fix(Source::Watch, T0 + 190_000, 0, at_m(150.0, 0.0))),
        ];
        assert_eq!(
            crate::api::ingest::store_batch(t.store.conn_mut(), &late).unwrap(),
            2
        );
        t.assert_clear(&c, "a late Watch edge across the purged phone window");
    }

    /// The verdict case: a Watch crossing on one local day is split in UTC by a Watch detour and a
    /// purged phone fix on another local day. The purge clears and rebuilds the crossing's day
    /// (lines and summary), and a late fix after the run does not draw it again.
    #[test]
    fn delete_area_rebuilds_another_days_crossing_of_a_purged_window() {
        let mut t = TempStore::new("purged-run-other-day");
        let c = circle_m(0.0, 0.0, 100.0);
        for p in [
            fix(Source::Watch, T0, 0, at_m(-300.0, 0.0)),
            fix(Source::Watch, T0 + 5_000, 60, at_m(0.0, 5_000.0)),
            fix(Source::Watch, T0 + 10_000, 0, at_m(300.0, 0.0)),
            fix(Source::Phone, T0 + 7_000, 60, at_m(0.0, 0.0)),
        ] {
            insert_point(t.store.conn(), &p).unwrap();
        }
        assert_eq!(t.days(), ["2026-06-14", "2026-06-15"]);
        t.warm();
        let summed = |t: &TempStore| {
            let rows =
                geometry::day_rows(t.store.conn(), "2026-06-14", "2026-06-14", None, 1).unwrap();
            rows[0].summary.map(|s| s.distance_m)
        };
        let fresh = |t: &TempStore| {
            let points = geometry::day_points(t.store.conn(), "2026-06-14").unwrap();
            let gaps = DeletedGaps::for_points(t.store.conn(), &points).unwrap();
            crate::geo::segments::summary(&points, &gaps).distance_m
        };
        // A stored summary, as a hub that served the day holds it.
        let before = fresh(&t);
        let generation = geometry::day_rows(t.store.conn(), "2026-06-14", "2026-06-14", None, 1)
            .unwrap()[0]
            .generation;
        geometry::put_summary(
            t.store.conn(),
            "2026-06-14",
            generation,
            &crate::store::geometry::StoredSummary {
                distance_m: before,
                duration_s: 10,
                max_speed_mps: None,
                point_count: 2,
            },
        )
        .unwrap();
        assert_eq!(summed(&t), Some(before));
        assert_eq!(delete_area(t.store.conn_mut(), &c).unwrap(), 1);
        t.assert_clear(&c, "after the purge");
        assert_ne!(summed(&t), Some(before), "the crossing's summary survived");
        let late = fix(Source::Watch, T0 + 9_000, 0, at_m(290.0, 0.0));
        assert_eq!(
            crate::api::ingest::store_batch(t.store.conn_mut(), &[late]).unwrap(),
            1
        );
        t.assert_clear(&c, "after a late fix after the run");
        // Only the late fix's 10 m to the far fix counts; nothing across the purged window.
        assert!((fresh(&t) - 10.0).abs() < 0.5, "{}", fresh(&t));
    }

    /// Issue #115: deleting one populated day read every stored point under the store lock. The
    /// scan now reads each source's span of that day and the point after it, and decides exactly
    /// what the full scan decides: the same removals and the same breaks, here with a second
    /// source, a fix of a neighbouring local day inside the span (UTC offset) and a break owed to
    /// a point two days later after a long gap.
    #[test]
    fn delete_day_scans_only_the_day_and_its_neighbours() {
        let t = TempStore::new("day-scan");
        let conn = t.store.conn();
        let day_ms = 86_400_000;
        // 2026-06-14T12:00:00Z.
        let base = T0 - 41_400_000;
        let tx = conn.unchecked_transaction().unwrap();
        // Thirty days of 100 phone fixes and 50 watch fixes each.
        for d in -15..15i64 {
            for k in 0..100 {
                let p = fix(
                    Source::Phone,
                    base + d * day_ms + k * 60_000,
                    0,
                    at_m(k as f64, 0.0),
                );
                insert_point(&tx, &p).unwrap();
            }
            for k in 0..50 {
                let p = fix(
                    Source::Watch,
                    base + d * day_ms + k * 90_000,
                    0,
                    at_m(0.0, k as f64),
                );
                insert_point(&tx, &p).unwrap();
            }
        }
        // Inside the target day's phone span, a fix that is a day later locally (+14:00).
        let p = fix(Source::Phone, base + 30 * 60_000 + 1, 840, at_m(5.0, 5.0));
        insert_point(&tx, &p).unwrap();
        tx.commit().unwrap();
        let day = crate::geo::format_utc_ms(base)[..10].to_owned();
        // The watch fixes after the target day are gone, so the next one is two days later.
        conn.execute(
            "DELETE FROM points WHERE source = 'watch' AND ts_ms > ?1 AND ts_ms < ?2",
            params![base + day_ms / 2, base + 2 * day_ms],
        )
        .unwrap();
        let total: i64 = conn
            .query_row("SELECT count(*) FROM points", [], |r| r.get(0))
            .unwrap();
        let total = usize::try_from(total).unwrap();

        let none = BTreeSet::new();
        let bounded = scan(conn, Target::Day(&day), &none, None).unwrap();
        let mut full = Scan::new(Target::Day(&day), &none, None);
        full.feed_all(conn).unwrap();
        let full = full.into_plan();
        assert_eq!(full.scanned, total);
        assert_eq!(bounded.deleted, full.deleted);
        assert_eq!(bounded.set_break, full.set_break);
        assert_eq!(bounded.days, full.days);
        assert_eq!(bounded.deleted.len(), 150);
        assert_eq!(bounded.set_break.len(), 3, "{:?}", bounded.days);
        // The day's 150 fixes, the other day's fix in its span and one successor per source.
        assert_eq!(bounded.scanned, 153, "of {total}");
        println!("delete day scan: {} of {total} rows", bounded.scanned);
    }

    /// A purge over the antimeridian removes the fixes on both sides of it.
    #[test]
    fn delete_area_reaches_across_the_antimeridian() {
        let mut t = TempStore::new("antimeridian");
        for (k, lon) in [(0, 179.9999), (1, -179.9999), (2, -179.99)] {
            let p = NewPoint {
                lat: 0.0,
                lon,
                ..fix(Source::Phone, T0 + k * 10_000, 0, (0.0, 0.0))
            };
            insert_point(t.store.conn(), &p).unwrap();
        }
        let c = Circle {
            lat: 0.0,
            lon: -179.9999,
            radius_m: 100.0,
        };
        assert_eq!(delete_area(t.store.conn_mut(), &c).unwrap(), 2);
    }

    /// Round 2 review: a short edge across the antimeridian next to the pole, 142 m from a
    /// 150 m circle's centre, was measured from its first end; placed that way the far end lay at
    /// 359.998 degrees and the edge seemed 3.7 km off, so the purge kept it in one order only.
    /// Either order now breaks it: no line at any level, no distance or duration in the summary.
    #[test]
    fn delete_area_breaks_an_antimeridian_edge_in_either_order() {
        let c = Circle {
            lat: 89.99,
            lon: 0.0,
            radius_m: 150.0,
        };
        let ends = [(89.98, 179.9995), (89.99136, -0.002)];
        for (order, (first, second)) in [(ends[0], ends[1]), (ends[1], ends[0])]
            .into_iter()
            .enumerate()
        {
            let mut t = TempStore::new(&format!("antimeridian-edge-{order}"));
            for (k, at) in [first, second].into_iter().enumerate() {
                let p = fix(Source::Gpx, T0 + k as i64 * 300_000, 0, at);
                insert_point(t.store.conn(), &p).unwrap();
            }
            t.warm();
            assert_eq!(delete_area(t.store.conn_mut(), &c).unwrap(), 0);
            for day in t.days() {
                for level in 0..4u8 {
                    let (lines, _) = cached_lines(t.store.conn(), &day, level).unwrap();
                    assert!(lines.is_empty(), "order {order} level {level}: {lines:?}");
                }
                let points = geometry::day_points(t.store.conn(), &day).unwrap();
                let gaps = DeletedGaps::for_points(t.store.conn(), &points).unwrap();
                let sum = crate::geo::segments::summary(&points, &gaps);
                assert_eq!((sum.distance_m, sum.duration_s), (0.0, 0), "order {order}");
            }
        }
    }

    /// xorshift64, so every run draws the same histories.
    struct Rng(u64);

    impl Rng {
        fn next(&mut self) -> u64 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            self.0
        }

        fn range(&mut self, lo: f64, hi: f64) -> f64 {
            lo + (hi - lo) * ((self.next() >> 11) as f64 / (1u64 << 53) as f64)
        }

        fn pick<T: Copy>(&mut self, xs: &[T]) -> T {
            xs[(self.next() % xs.len() as u64) as usize]
        }
    }

    /// Random walks of three sources around midnight with a UTC offset drawn per fix, a random
    /// circle purged: no level of any day draws into it. With `approach`, the phone first flies in
    /// from far north and bends round the circle, so simplification measures a long stretch whose
    /// start lies far from the circle (issue #122).
    fn purge_random_circles(seed: u64, trials: usize, approach: bool) {
        let mut rng = Rng(seed);
        for trial in 0..trials {
            let mut t = TempStore::new(&format!("property-{seed}-{trial}"));
            // Approach trials keep the circle and the bend small: a bend under 60 m measured
            // around the flight's start is what an unsafe simplifier drops.
            let max_r = if approach { 60.0 } else { 300.0 };
            let (cx, cy, r) = (
                rng.range(-600.0, 600.0),
                rng.range(-600.0, 600.0),
                rng.range(MIN_RADIUS_M, max_r),
            );
            let c = circle_m(cx, cy, r);
            let tx = t.store.conn_mut().transaction().unwrap();
            for source in [Source::Phone, Source::Health, Source::Gpx] {
                let mut ts = T0 + rng.range(-600_000.0, 600_000.0) as i64;
                let (mut x, mut y) = (rng.range(-800.0, 800.0), rng.range(-800.0, 800.0));
                if approach && source == Source::Phone {
                    // South from 20 to 30 degrees further north along the circle's meridian,
                    // round it by a bend 10 to 60 m beyond the keep margin.
                    let side = rng.pick(&[-1.0, 1.0]);
                    let bend = side * (r + KEEP_MARGIN_M + rng.range(10.0, 60.0));
                    let far = rng.range(2.2e6, 3.3e6);
                    let mut path: Vec<(f64, f64)> = (1..=30)
                        .rev()
                        .map(|k| (cx, cy + 5_000.0 + far * f64::from(k) / 30.0))
                        .collect();
                    path.extend([(cx, cy + 5_000.0), (cx + bend, cy), (cx, cy - 5_000.0)]);
                    let n = path.len() as i64;
                    for (k, (px, py)) in path.into_iter().enumerate() {
                        // Over 600 s before the walk, so the flight is a segment of its own. A
                        // step of up to 110 km takes 400 s: at more than 340 m/s the jump rule
                        // would cut the line apart.
                        let at = ts - 660_000 - (n - k as i64) * 400_000;
                        insert_point(&tx, &fix(source, at, 0, at_m(px, py))).unwrap();
                    }
                }
                for _ in 0..40 {
                    let offset = rng.pick(&[0, 0, 60, -60, -600]);
                    insert_point(&tx, &fix(source, ts, offset, at_m(x, y))).unwrap();
                    ts += rng.range(20_000.0, 200_000.0) as i64;
                    let (dir, step) =
                        (rng.range(0.0, std::f64::consts::TAU), rng.range(0.0, 300.0));
                    x = (x + step * dir.cos()).clamp(-900.0, 900.0);
                    y = (y + step * dir.sin()).clamp(-900.0, 900.0);
                }
            }
            tx.commit().unwrap();
            t.warm();
            delete_area(t.store.conn_mut(), &c).unwrap();
            t.assert_clear(&c, &format!("seed {seed} trial {trial}"));
        }
    }

    #[test]
    fn delete_area_property_no_level_enters_a_purged_circle() {
        purge_random_circles(0x5eed_0113, 60, false);
        purge_random_circles(0x5eed_0122, 60, true);
    }

    #[test]
    fn delete_area_body_rules() {
        let ok = parse_circle(br#"{"lat":50,"lon":10,"radius_m":10}"#).unwrap();
        assert_eq!(ok.radius_m, 10.0);
        assert!(parse_circle(br#"{"lat":50,"lon":10,"radius_m":5000}"#).is_ok());
        let code = |b: &[u8]| parse_circle(b).unwrap_err().code;
        assert_eq!(
            code(br#"{"lat":50,"lon":10,"radius_m":9.9}"#),
            "invalid_radius"
        );
        assert_eq!(
            code(br#"{"lat":50,"lon":10,"radius_m":5001}"#),
            "invalid_radius"
        );
        assert_eq!(code(br#"{"lat":50,"lon":10}"#), "invalid_body");
        // The schema says object: a positional array must not fill the fields.
        assert_eq!(code(br#"[50,10,100]"#), "invalid_body");
        assert_eq!(code(b" \n[50.0, 10.0, 100.0]"), "invalid_body");
        // The plain hub's live parsers (with the optional cutoff) refuse arrays too.
        assert_eq!(
            parse_area(br#"[50,10,100]"#).unwrap_err().code,
            "invalid_body"
        );
        assert_eq!(
            parse_area(br#"[50,10,100,5]"#).unwrap_err().code,
            "invalid_body"
        );
        assert_eq!(
            parse_day_cutoff(br#"[5]"#).unwrap_err().code,
            "invalid_body"
        );
        assert!(parse_area(br#"{"lat":50,"lon":10,"radius_m":100,"before_ms":5}"#).is_ok());
        assert_eq!(parse_day_cutoff(br#"{"before_ms":5}"#).unwrap(), Some(5));
        assert_eq!(
            code(br#"{"lat":91,"lon":10,"radius_m":100}"#),
            "invalid_body"
        );
        assert_eq!(
            code(br#"{"lat":50,"lon":181,"radius_m":100}"#),
            "invalid_body"
        );
        assert_eq!(
            code(br#"{"lat":50,"lon":10,"radius_m":"100"}"#),
            "invalid_body"
        );
        assert_eq!(
            code(br#"{"lat":50,"lon":10,"radius_m":100,"name":"home"}"#),
            "invalid_body"
        );
        assert_eq!(
            code(br#"{"lat":50,"lat":50,"lon":10,"radius_m":100}"#),
            "invalid_body"
        );
    }
}
