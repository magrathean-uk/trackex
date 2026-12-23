//! Read-only HTTP admission for an explicitly configured recovery history.

use std::collections::BTreeSet;
use std::path::PathBuf;
use std::sync::{Arc, Mutex as BlockingMutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};
use std::{fs, path::Path};

use axum::body::Body;
use axum::extract::{Request, State};
use axum::http::{HeaderMap, HeaderName, HeaderValue, Method, StatusCode, Uri, header};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use rusqlite::{Connection, OpenFlags};
use serde::Deserialize;
use tokio::sync::{Mutex, OwnedMutexGuard};

use crate::api::{ApiError, ApiState, Clock, buffer_history_body};
use crate::config::RecoveryConfig;
use crate::recovery::TrustedHead;
use crate::recovery::witness::{Error as WitnessError, ProofCache, Settlement, Witness};

const RECOVERY_OPT_IN: &str = "trackex-recovery";
const RECOVERY_ID: &str = "trackex-recovery-id";
const RESTORE_GENERATION: &str = "trackex-restore-generation";
const HISTORY_REVISION: &str = "trackex-history-revision";
const OPERATION_ID: &str = "trackex-operation-id";

#[derive(Clone)]
pub struct RecoveryGate {
    inner: Arc<Inner>,
}

struct Inner {
    database: PathBuf,
    authority: PathBuf,
    journal: PathBuf,
    deltas: PathBuf,
    serial: Arc<Mutex<()>>,
    proofs: Arc<ProofCache>,
    /// The result of the last readiness proof and when it was made.
    readiness: BlockingMutex<Option<(Instant, bool)>>,
    /// Held by the one readiness proof that runs; every other readiness check waits for its result.
    readiness_proof: Arc<Mutex<()>>,
    hold_log: BlockingMutex<HoldLog>,
    /// How long a credential record write may take before the request fails and releases its locks.
    credential_write_limit: Duration,
}

/// How long the independent credential record write may take by default. Its fsyncs are fast on
/// a healthy volume; a hung one must not hold the request serial and the witness lock for ever.
const CREDENTIAL_WRITE_LIMIT: Duration = Duration::from_secs(15);

/// How long a readiness result answers further checks. `/readyz` needs no bearer, so this bounds how
/// often a stranger can make the hub run a proof, and how long a new hold goes unreported there.
const READINESS_REUSE: Duration = Duration::from_secs(5);

/// The reason a preflight gives for an ordinary revision that is not finished: a request still at
/// work, or an interrupted one.
const UNFINISHED_REVISION: &str = "recovery authority has an unfinished revision";

/// Most reasons logged for one hold.
const MAX_HOLD_REASONS: usize = 8;

/// The reasons logged for the present hold: each once, however many requests meet it, and one line
/// when a proof succeeds again, so that no caller can fill the log.
#[derive(Default)]
struct HoldLog {
    reasons: BTreeSet<String>,
}

impl HoldLog {
    /// The line to log for a failed check, if any.
    fn held(&mut self, reason: &str) -> Option<String> {
        (self.reasons.len() < MAX_HOLD_REASONS && self.reasons.insert(reason.to_owned()))
            .then(|| format!("trackex-hub: history held: {reason}"))
    }

    /// The line to log for a full proof, if any.
    fn proved(&mut self) -> Option<&'static str> {
        (!std::mem::take(&mut self.reasons).is_empty())
            .then_some("trackex-hub: history proved again; no longer held")
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PreflightAuthority {
    version: u32,
    head: TrustedHead,
    pending: Option<serde_json::Value>,
    enrolling: bool,
    #[serde(default)]
    activation: Option<serde_json::Value>,
}

/// Per-request recovery authority. The middleware keeps this handle alive until the response
/// finishes and exposes it to managed handlers, which use the already-held witness lock instead
/// of trying to acquire the process flock again. A write whose client hung up keeps running and
/// holds this handle, so the next request waits for the serial instead of meeting a held flock.
pub struct ManagedAdmission {
    head: BlockingMutex<TrustedHead>,
    witness: BlockingMutex<Witness>,
    deltas: PathBuf,
    /// Declared after the witness, so its flock is free by the time the next request's turn comes.
    _serial: OwnedMutexGuard<()>,
}

/// A full proof with the locks it was made under, released in this order.
struct Verified {
    head: TrustedHead,
    witness: Witness,
    serial: OwnedMutexGuard<()>,
}

impl ManagedAdmission {
    pub(crate) fn head(&self) -> TrustedHead {
        self.head
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    pub(crate) fn deltas(&self) -> &Path {
        &self.deltas
    }

    pub(crate) fn with_witness<T>(&self, f: impl FnOnce(&mut Witness, &mut TrustedHead) -> T) -> T {
        let mut witness = self.witness.lock().unwrap_or_else(PoisonError::into_inner);
        let mut head = self.head.lock().unwrap_or_else(PoisonError::into_inner);
        f(&mut witness, &mut head)
    }
}

impl RecoveryGate {
    pub fn new(database: PathBuf, config: RecoveryConfig) -> Self {
        Self {
            inner: Arc::new(Inner {
                database,
                authority: config.authority,
                journal: config.journal,
                deltas: config.deltas,
                serial: Arc::default(),
                proofs: Arc::default(),
                readiness: BlockingMutex::default(),
                readiness_proof: Arc::default(),
                hold_log: BlockingMutex::default(),
                credential_write_limit: CREDENTIAL_WRITE_LIMIT,
            }),
        }
    }

    /// Bound the credential record write by `limit` instead of the default (tests).
    #[doc(hidden)]
    pub fn with_credential_write_limit(mut self, limit: Duration) -> Self {
        // Built before the gate is shared, so the Arc has one owner.
        if let Some(inner) = Arc::get_mut(&mut self.inner) {
            inner.credential_write_limit = limit;
        }
        self
    }

    /// Full logical-history scans and proofs this gate has run, for scale and abuse checks.
    #[doc(hidden)]
    pub fn proof_counts(&self) -> (u64, u64) {
        (
            self.inner.proofs.verifications(),
            self.inner.proofs.full_scans(),
        )
    }

    /// A readiness check shares the request lock and validates without opening a writer. Checks
    /// within [`READINESS_REUSE`] of the last result get that result, and concurrent ones share one
    /// proof. Only the proof runs in a task of its own: a caller that hangs up neither stops it nor
    /// starts another, and one that hangs up while it waits for its turn leaves nothing behind.
    pub async fn ready(&self) -> bool {
        if let Some(ready) = self.recent_readiness() {
            return ready;
        }
        let proof = Arc::clone(&self.inner.readiness_proof).lock_owned().await;
        if let Some(ready) = self.recent_readiness() {
            return ready;
        }
        let gate = self.clone();
        tokio::spawn(async move {
            let _proof = proof;
            let serial = Arc::clone(&gate.inner.serial).lock_owned().await;
            let ready = gate.verify(false, serial).await.is_ok();
            // The proof has replaced an earlier result itself, while it still held the serial.
            gate.readiness().get_or_insert((Instant::now(), ready));
            ready
        })
        .await
        .unwrap_or(false)
    }

    fn readiness(&self) -> MutexGuard<'_, Option<(Instant, bool)>> {
        self.inner
            .readiness
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    fn recent_readiness(&self) -> Option<bool> {
        self.readiness()
            .filter(|(at, _)| at.elapsed() < READINESS_REUSE)
            .map(|(_, ready)| ready)
    }

    /// Logs why the history is held, once per reason and hold.
    fn log_hold(&self, reason: &str) {
        let line = self
            .inner
            .hold_log
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .held(reason);
        if let Some(line) = line {
            crate::api::log_stderr(&line);
        }
    }

    /// Records a full proof or its failure: the reason for a hold, or its end, goes to the log, and
    /// an earlier readiness result is replaced by this one.
    fn note_proof(&self, failure: Option<&String>) {
        if let Some(last) = self.readiness().as_mut() {
            *last = (Instant::now(), failure.is_none());
        }
        if let Some(reason) = failure {
            self.log_hold(reason);
            return;
        }
        let line = self
            .inner
            .hold_log
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .proved();
        if let Some(line) = line {
            crate::api::log_stderr(line);
        }
    }

    /// Prove a warmer read or cache write without settling an interrupted revision.
    /// The caller holds both guards for the database step, and releases them before building.
    pub(super) async fn admit_warmer(&self) -> Result<(Witness, OwnedMutexGuard<()>), ApiError> {
        let serial = Arc::clone(&self.inner.serial).lock_owned().await;
        let verified = self
            .verify(false, serial)
            .await
            .map_err(|_| history_unavailable("history recovery proof is unavailable"))?;
        Ok((verified.witness, verified.serial))
    }

    /// Settle an interrupted ordinary revision with the offline proofs before serving: commit it
    /// when SQLite holds the prepare, abort it when SQLite holds the exact predecessor. Returns
    /// `None` when nothing is pending; any failed proof leaves the history held.
    pub fn settle_interrupted(&self) -> Result<Option<Settlement>, String> {
        settle_blocking(
            &self.inner.database,
            &self.inner.authority,
            &self.inner.journal,
            &self.inner.deltas,
            &self.inner.proofs,
        )
    }

    /// The cheap check every `/v1` request passes first: private roots and an authority file
    /// that is neither enrolling nor activating, and not pending unless `allow_pending` lets an
    /// ordinary interrupted revision through to be settled after bearer recognition. It reads no
    /// journal or history.
    async fn preflight(&self, allow_pending: bool) -> Result<PathBuf, String> {
        let inner = Arc::clone(&self.inner);
        tokio::task::spawn_blocking(move || {
            preflight(
                &inner.database,
                &inner.authority,
                &inner.journal,
                &inner.deltas,
                allow_pending,
            )
        })
        .await
        .map_err(|e| format!("recovery admission task failed: {e}"))?
    }

    /// Whether a pairing code names a redeemable invitation, read through a read-only connection
    /// so an unproved database is neither migrated, created nor written.
    async fn invitation_open(
        &self,
        database: PathBuf,
        code_hash: [u8; 32],
        clock: Clock,
    ) -> Option<bool> {
        tokio::task::spawn_blocking(move || {
            let conn = Connection::open_with_flags(
                &database,
                OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
            )
            .ok()?;
            crate::store::invitations::is_redeemable(&conn, &code_hash, clock()).ok()
        })
        .await
        .ok()?
    }

    /// Whether a presented bearer belongs to a current or grace device, or may still ask for the
    /// successor of a rotation (`require_bearer` then lets it do only that), read through a
    /// read-only connection so an unproved database is neither migrated, created nor written.
    async fn recognises(&self, database: PathBuf, bearer: &str, clock: Clock) -> Option<bool> {
        let hash = crate::auth::token::sha256(bearer.as_bytes());
        tokio::task::spawn_blocking(move || {
            let conn = Connection::open_with_flags(
                &database,
                OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
            )
            .ok()?;
            crate::store::auth::recognises_for_rotation(&conn, &hash, &*clock).ok()
        })
        .await
        .ok()?
    }

    /// Prove the journal and history once at service start, through the serving cache so the
    /// first request reuses the result. The error names a version 1 history explicitly
    /// ([`crate::recovery::is_legacy_digest`]). Evidence missing from the deltas root does not hold
    /// the history, so it is logged here, before the owner needs it for a restore.
    pub fn open_check(&self) -> Result<(), String> {
        let (_, witness) = prove_blocking(
            &self.inner.database,
            &self.inner.authority,
            &self.inner.journal,
            &self.inner.deltas,
            &self.inner.proofs,
        )?;
        let gaps = witness
            .replay_gaps()
            .unwrap_or_else(|e| vec![format!("the deltas root cannot be checked: {e}")]);
        for gap in gaps {
            crate::api::log_stderr(&format!("trackex-hub: warning: {gap}"));
        }
        Ok(())
    }

    /// Prove the journal and history. With `settle`, an ordinary pending prepare is settled first
    /// (only for requests whose bearer has already been recognised, so no unauthenticated request
    /// can force settlement proofs). The proof owns the request serial, which it gives back with its
    /// result: a caller that hangs up does not stop it, and the next request waits until it is done.
    async fn verify(&self, settle: bool, serial: OwnedMutexGuard<()>) -> Result<Verified, String> {
        let gate = self.clone();
        tokio::task::spawn_blocking(move || {
            let Inner {
                database,
                authority,
                journal,
                deltas,
                proofs,
                ..
            } = &*gate.inner;
            // A prepare left by an interrupted writer in this process is settled here, under the
            // request serial, rather than holding every request until a restart.
            if settle && pending_revision(authority) {
                match settle_blocking(database, authority, journal, deltas, proofs) {
                    Ok(settlement) => log_settlement(settlement.as_ref()),
                    Err(error) => crate::api::log_stderr(&format!(
                        "trackex-hub: interrupted revision held: {error}"
                    )),
                }
            }
            let proved = prove_blocking(database, authority, journal, deltas, proofs);
            gate.note_proof(proved.as_ref().err());
            proved.map(|(head, witness)| Verified {
                head,
                witness,
                serial,
            })
        })
        .await
        .unwrap_or_else(|e| {
            let error = format!("recovery admission task failed: {e}");
            self.note_proof(Some(&error));
            Err(error)
        })
    }
}

/// Preflight, then prove the journal and history read-only through the serving cache.
fn prove_blocking(
    database: &Path,
    authority: &Path,
    journal: &Path,
    deltas: &Path,
    proofs: &Arc<ProofCache>,
) -> Result<(TrustedHead, Witness), String> {
    let database = preflight(database, authority, journal, deltas, false)?;
    let mut conn = Connection::open_with_flags(
        &database,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| e.to_string())?;
    let version: u32 = conn
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .map_err(|e| e.to_string())?;
    if version != crate::store::migrations::LATEST {
        return Err(format!(
            "database schema version {version} is not current; stop the hub and run \
             `trackex-hub migrate`"
        ));
    }
    let witness = Witness::lock_cached(authority, journal, &conn, Arc::clone(proofs))
        .and_then(|witness| witness.with_records(deltas))
        .map_err(witness_message)?;
    let head = witness.read(&mut conn).map_err(witness_message)?;
    crate::recovery::credentials::check(authority, &conn, &head)?;
    Ok((head, witness))
}

/// The gate plus the API state, whose clock bearer recognition shares with `require_bearer` and
/// whose pairing back-off a refused invitation counts against.
#[derive(Clone)]
pub(crate) struct GateState {
    pub(crate) gate: RecoveryGate,
    pub(crate) api: ApiState,
}

/// Report a settlement without operation IDs, keys or history content.
pub fn log_settlement(settlement: Option<&Settlement>) {
    match settlement {
        Some(Settlement::Committed(head)) => crate::api::log_stderr(&format!(
            "trackex-hub: settled interrupted revision {} (generation {})",
            head.revision, head.generation
        )),
        Some(Settlement::Aborted(head)) => crate::api::log_stderr(&format!(
            "trackex-hub: aborted unacknowledged prepare; history stays at revision {} (generation {})",
            head.revision, head.generation
        )),
        None => {}
    }
}

/// Cheap check for an ordinary pending prepare; anything unreadable is left to the preflight.
fn pending_revision(authority: &Path) -> bool {
    read_private(&authority.join("authority.json"))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<PreflightAuthority>(&bytes).ok())
        .is_some_and(|trusted| {
            trusted.version == 1
                && !trusted.enrolling
                && trusted.activation.is_none()
                && trusted.pending.is_some()
        })
}

fn settle_blocking(
    database: &Path,
    authority: &Path,
    journal: &Path,
    deltas: &Path,
    proofs: &Arc<ProofCache>,
) -> Result<Option<Settlement>, String> {
    let (authority, journal, deltas) = checked_roots(authority, journal, deltas)?;
    let database = checked_database(database, &journal)?;
    let mut conn = Connection::open_with_flags(
        &database,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| e.to_string())?;
    conn.pragma_update(None, "synchronous", "FULL")
        .map_err(|e| e.to_string())?;
    crate::store::flush_drive_cache(&conn).map_err(|e| e.to_string())?;
    crate::store::scrub_deletes(&conn).map_err(|e| e.to_string())?;
    let version: u32 = conn
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .map_err(|e| e.to_string())?;
    if version != crate::store::migrations::LATEST {
        return Err(format!(
            "database schema version {version} is not current; stop the hub and run \
             `trackex-hub migrate`"
        ));
    }
    // The serving cache: settling or aborting clears it, so the next proof runs in full.
    let mut witness = Witness::lock_cached(&authority, &journal, &conn, Arc::clone(proofs))
        .and_then(|witness| witness.with_records(&deltas))
        .map_err(witness_message)?;
    let settled = witness
        .settle_interrupted(&mut conn, &deltas)
        .map_err(witness_message)?;
    if settled.is_some() {
        // A settled delete's removed rows may still sit in WAL frames (issue 271).
        crate::store::truncate_wal(&conn);
    }
    Ok(settled)
}

fn checked_roots(
    authority: &Path,
    journal: &Path,
    deltas: &Path,
) -> Result<(PathBuf, PathBuf, PathBuf), String> {
    let authority = private_root(authority)?;
    let journal = private_root(journal)?;
    let deltas = private_root(deltas)?;
    if authority.starts_with(&journal)
        || journal.starts_with(&authority)
        || authority.starts_with(&deltas)
        || deltas.starts_with(&authority)
        || journal.starts_with(&deltas)
        || deltas.starts_with(&journal)
    {
        return Err("recovery roots overlap".to_owned());
    }
    Ok((authority, journal, deltas))
}

fn checked_database(database: &Path, journal: &Path) -> Result<PathBuf, String> {
    use std::os::unix::fs::PermissionsExt;

    let metadata = fs::symlink_metadata(database).map_err(|error| error.to_string())?;
    if !metadata.file_type().is_file() || metadata.permissions().mode() & 0o077 != 0 {
        return Err("database path is not a private regular file".to_owned());
    }
    let database = fs::canonicalize(database).map_err(|error| error.to_string())?;
    if !database.starts_with(journal) {
        return Err("database is outside the recovery journal root".to_owned());
    }
    Ok(database)
}

/// Roots, authority flags and database file checks; the journal and history are proved later.
fn preflight(
    database: &Path,
    authority: &Path,
    journal: &Path,
    deltas: &Path,
    allow_pending: bool,
) -> Result<PathBuf, String> {
    let (authority, journal, _) = checked_roots(authority, journal, deltas)?;
    let authority_bytes = read_private(&authority.join("authority.json"))?;
    let trusted: PreflightAuthority = serde_json::from_slice(&authority_bytes)
        .map_err(|error| format!("cannot read recovery authority: {error}"))?;
    let pending = trusted.pending.is_some();
    if trusted.version != 1 || trusted.enrolling || trusted.activation.is_some() {
        return Err("recovery authority is held".to_owned());
    }
    if pending && !allow_pending {
        return Err(UNFINISHED_REVISION.to_owned());
    }
    // A pending prepare's tip is the prepare itself; the settlement proves it later.
    if !pending && trusted.head.journal_tip != trusted.head.committed_hash {
        return Err("recovery authority has an unresolved tail".to_owned());
    }
    checked_database(database, &journal)
}

fn private_root(path: &Path) -> Result<PathBuf, String> {
    use std::os::unix::fs::PermissionsExt;

    let canonical = fs::canonicalize(path).map_err(|error| error.to_string())?;
    if canonical != path
        || !canonical.is_dir()
        || fs::metadata(&canonical)
            .map_err(|error| error.to_string())?
            .permissions()
            .mode()
            & 0o077
            != 0
    {
        return Err("recovery root must be canonical and private".to_owned());
    }
    Ok(canonical)
}

fn read_private(path: &Path) -> Result<Vec<u8>, String> {
    use std::io::Read;
    use std::os::unix::fs::OpenOptionsExt;
    use std::os::unix::fs::PermissionsExt;

    let mut file = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .map_err(|error| error.to_string())?;
    let metadata = file.metadata().map_err(|error| error.to_string())?;
    if !metadata.is_file() || metadata.permissions().mode() & 0o077 != 0 {
        return Err("recovery proof file is not private".to_owned());
    }
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes)
        .map_err(|error| error.to_string())?;
    Ok(bytes)
}

fn witness_message(error: WitnessError) -> String {
    error.to_string()
}

fn is_v1(path: &str) -> bool {
    path == "/v1" || path.starts_with("/v1/")
}

fn is_receipt(path: &str) -> bool {
    ["/v1/history/deletions/", "/v1/history/inputs/"]
        .into_iter()
        .any(|prefix| {
            path.strip_prefix(prefix)
                .is_some_and(|tail| !tail.is_empty() && !tail.contains('/'))
        })
}

fn is_history_read(method: &Method, path: &str) -> bool {
    matches!(*method, Method::GET | Method::HEAD)
        && (path == "/v1/history/status"
            || is_receipt(path)
            || path == "/v1/days"
            || path
                .strip_prefix("/v1/days/")
                .is_some_and(|tail| !tail.is_empty() && !tail.contains('/'))
            || path == "/v1/tracks"
            || path == "/v1/tiles/summary"
            || path.strip_prefix("/v1/tiles/").is_some_and(|tail| {
                let parts: Vec<_> = tail.split('/').collect();
                parts.len() == 3 && parts.iter().all(|part| !part.is_empty())
            }))
}

pub(crate) fn is_history_mutation(method: &Method, path: &str) -> bool {
    (method == Method::POST
        && matches!(
            path,
            "/v1/ingest/overland"
                | super::ingest::WATCH_GAPS_PATH
                | "/v1/points/delete-area"
                | "/v1/points/delete-keys"
        ))
        || (method == Method::DELETE
            && path
                .strip_prefix("/v1/days/")
                .is_some_and(|tail| !tail.is_empty() && !tail.contains('/')))
}

fn history_unavailable(message: &'static str) -> ApiError {
    ApiError::new(
        StatusCode::SERVICE_UNAVAILABLE,
        "history_unavailable",
        message,
    )
}

fn held(message: &'static str) -> Response {
    history_unavailable(message).into_response()
}

fn changed() -> Response {
    ApiError::new(
        StatusCode::CONFLICT,
        "history_recovery_changed",
        "history recovery changed",
    )
    .into_response()
}

fn value<'a>(headers: &'a HeaderMap, name: &'static str) -> Option<&'a str> {
    let all = headers.get_all(name);
    let mut values = all.iter();
    let value = values.next()?.to_str().ok()?;
    values.next().is_none().then_some(value)
}

/// The canonical authorised revision of a managed day or area deletion.
pub(crate) fn authorised_revision(headers: &HeaderMap) -> Option<u64> {
    value(headers, HISTORY_REVISION).and_then(canonical_revision)
}

pub(crate) fn operation_id(headers: &HeaderMap) -> Option<String> {
    value(headers, OPERATION_ID).map(str::to_owned)
}

fn response_metadata(response: &mut Response, head: &TrustedHead) {
    let generation = head.generation.to_string();
    let revision = head.revision.to_string();
    for (name, value) in [
        (RECOVERY_ID, head.identity.as_str()),
        (RESTORE_GENERATION, generation.as_str()),
        (HISTORY_REVISION, revision.as_str()),
    ] {
        if let Ok(value) = HeaderValue::from_str(value)
            && let Ok(name) = HeaderName::from_bytes(name.as_bytes())
        {
            response.headers_mut().insert(name, value);
        }
    }
}

fn canonical_revision(value: &str) -> Option<u64> {
    let revision = value.parse::<u64>().ok()?;
    (revision <= i64::MAX as u64 && revision.to_string() == value).then_some(revision)
}

fn query_has_cursor(uri: &Uri) -> bool {
    uri.query().is_some_and(|query| {
        query.split('&').any(|field| {
            let key = field.split_once('=').map_or(field, |(key, _)| key);
            decode_query_key(key).is_some_and(|key| key == b"cursor")
        })
    })
}

fn decode_query_key(key: &str) -> Option<Vec<u8>> {
    let bytes = key.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        match bytes[index] {
            b'+' => decoded.push(b' '),
            b'%' => {
                let high = hex_nibble(*bytes.get(index + 1)?)?;
                let low = hex_nibble(*bytes.get(index + 2)?)?;
                decoded.push((high << 4) | low);
                index += 2;
            }
            byte => decoded.push(byte),
        }
        index += 1;
    }
    Some(decoded)
}

fn hex_nibble(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

/// Admission order: a cheap authority preflight (503 while held), the opt-in header, bearer
/// recognition for every route but pairing (401), a read-only invitation check for pairing (401
/// or 429 through the pairing back-off), and only then the journal and history proof. A `/v1`
/// request without a recognised bearer or a redeemable invitation therefore never reaches proof
/// work; `/readyz`, which needs neither, reuses its last result ([`RecoveryGate::ready`]).
/// An interrupted ordinary revision is settled (committed or aborted, fail-closed) only after a
/// bearer is recognised; until then pairing and readiness stay held.
pub(crate) async fn admit_request(
    State(GateState { gate, api }): State<GateState>,
    mut request: Request,
    next: Next,
) -> Response {
    if !is_v1(request.uri().path()) {
        return next.run(request).await;
    }

    let path = request.uri().path().to_owned();
    let method = request.method().clone();
    let is_pair = method == Method::POST && path == "/v1/pair";
    let is_mutation = is_history_mutation(&method, &path);
    // Credential changes disclose no history and never advance the witnessed history revision.
    let credential_action = if method == Method::POST {
        match path.as_str() {
            "/v1/device/rotate" => Some("rotate"),
            "/v1/device/revoke" => Some("revoke"),
            _ => None,
        }
    } else {
        None
    };
    let mut pair_bytes = None;
    if is_pair || is_mutation || credential_action.is_some() {
        // Refuse an unrecognised bearer before buffering its body. Check again after acquiring
        // the serial lock because the grant or the authority may change during the read.
        if let Err(error) = pre_admit(&gate, &api, request.headers(), is_pair, false).await {
            return error.into_response();
        }
        if is_pair {
            let (parts, body) = request.into_parts();
            let bytes = match crate::auth::pair_body(body).await {
                Ok(bytes) => bytes,
                Err(error) => return error.into_response(),
            };
            request = Request::from_parts(parts, Body::from(bytes.clone()));
            pair_bytes = Some(bytes);
        } else if let Some(action) = credential_action {
            let (parts, body) = request.into_parts();
            if let Err(error) = crate::auth::require_empty_body(&parts.headers, body, action).await
            {
                return error.into_response();
            }
            request = Request::from_parts(parts, Body::empty());
        } else {
            request = match buffer_history_body(request).await {
                Ok(request) => request,
                Err(error) => return error.into_response(),
            };
        }
    }

    let serial = Arc::clone(&gate.inner.serial).lock_owned().await;
    let database = match pre_admit(&gate, &api, request.headers(), is_pair, true).await {
        Ok(database) => database,
        Err(error) => return error.into_response(),
    };
    if let Some(bytes) = pair_bytes {
        // Refuse an unknown, used or expired invitation before a cold proof can run.
        let peer = crate::auth::pair_peer(&request);
        let code_hash = match crate::auth::pair_code_hash(&bytes) {
            Ok(hash) => hash,
            Err(error) => return error.into_response(),
        };
        match gate.invitation_open(database, code_hash, api.clock()).await {
            Some(true) => {}
            Some(false) => return crate::auth::pair_refused(&api, peer).into_response(),
            None => {
                gate.log_hold("the invitations could not be read");
                return held("history recovery proof is unavailable");
            }
        }
    }
    let Ok(verified) = gate.verify(!is_pair, serial).await else {
        return held("history recovery proof is unavailable");
    };
    let head = verified.head.clone();
    let is_status = path == "/v1/history/status";
    if !is_status && !is_pair && credential_action.is_none() {
        let supplied_id = value(request.headers(), RECOVERY_ID);
        let supplied_generation = value(request.headers(), RESTORE_GENERATION);
        let expected_generation = head.generation.to_string();
        if supplied_id.is_none() || supplied_generation.is_none() {
            return held("expected recovery identity and generation are required");
        }
        if supplied_id != Some(head.identity.as_str())
            || supplied_generation != Some(expected_generation.as_str())
        {
            return changed();
        }

        if is_mutation {
            // Day and area predicates have no measurement-time cutoff. They name the revision the
            // owner authorised; the witness keeps every point input revisions after it inserted
            // (except listed batches the calling device submitted itself), and only after a
            // same-ID retry has had its stored receipt refuses a revision ahead of the head, or one
            // whose committed record is not under this identity and generation. This gate has no
            // journal, so it checks the revision is canonical only.
            if method == Method::DELETE || path == "/v1/points/delete-area" {
                let Some(revision) = value(request.headers(), HISTORY_REVISION) else {
                    return held("an authorised history revision is required for this deletion");
                };
                if canonical_revision(revision).is_none() {
                    return changed();
                }
            }
            let Some(operation_id) = value(request.headers(), OPERATION_ID) else {
                return held("a stable operation ID is required for this mutation");
            };
            if !crate::store::points::is_run_token(operation_id) {
                return held("the stable operation ID is invalid");
            }
        } else if !is_history_read(&method, &path) {
            return held("history operations are held pending recovery-aware support");
        }

        if !is_mutation {
            let has_cursor = query_has_cursor(request.uri());
            let has_cache_validator = request.headers().contains_key(header::IF_NONE_MATCH)
                || request.headers().contains_key(header::IF_MODIFIED_SINCE);
            let supplied_revision = value(request.headers(), HISTORY_REVISION);
            let expected_revision = head.revision.to_string();
            if has_cursor || has_cache_validator {
                if supplied_revision.is_none() {
                    return held(
                        "history revision is required to reuse a cursor or cache validator",
                    );
                }
                if supplied_revision != Some(expected_revision.as_str()) {
                    return changed();
                }
            } else if supplied_revision.is_some_and(|value| canonical_revision(value).is_none()) {
                return changed();
            }

            // Existing ETags cover response bytes but not the recovery generation. Until the wire
            // validator binds that generation, return a fresh page instead of reusing a stale 304.
            request.headers_mut().remove(header::IF_NONE_MATCH);
            request.headers_mut().remove(header::IF_MODIFIED_SINCE);
        }
    }

    request.extensions_mut().insert(head);
    let admission = Arc::new(ManagedAdmission {
        head: BlockingMutex::new(verified.head),
        witness: BlockingMutex::new(verified.witness),
        deltas: gate.inner.deltas.clone(),
        _serial: verified.serial,
    });
    request.extensions_mut().insert(Arc::clone(&admission));
    let mut response = next.run(request).await;
    if (is_pair || credential_action.is_some()) && response.status().is_success() {
        // Raise the independent credential record while the witness lock is still held, so a
        // volume rollback straight after this change is held at the next start.
        let (database, authority) = (gate.inner.database.clone(), gate.inner.authority.clone());
        let head = admission.head();
        let limit = gate.inner.credential_write_limit;
        let held_admission = Arc::clone(&admission);
        // The detached task owns the admission with both locks, so a cancelled request cannot
        // release them while the write runs. It also bounds the write: a hung authority fsync
        // fails the request after `limit` and releases both locks, and the write, abandoned,
        // never lands once the fsync returns. Success is only ever reported after the fsync.
        let raising = tokio::spawn(async move {
            let _held = held_admission;
            let abandon = crate::recovery::witness::Abandon::default();
            let work = tokio::task::spawn_blocking({
                let abandon = abandon.clone();
                move || {
                    let conn = Connection::open_with_flags(
                        &database,
                        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
                    )
                    .map_err(|e| e.to_string())?;
                    crate::recovery::credentials::check_unless(
                        &authority,
                        &conn,
                        &head,
                        Some(&abandon),
                    )
                }
            });
            match tokio::time::timeout(limit, work).await {
                Ok(done) => done.map_err(|e| e.to_string()).and_then(|raised| raised),
                Err(_) => {
                    abandon.set();
                    Err(format!(
                        "the credential record write did not finish within {} seconds",
                        limit.as_secs_f32()
                    ))
                }
            }
        });
        let raised = raising
            .await
            .map_err(|e| e.to_string())
            .and_then(|raised| raised);
        if let Err(error) = raised {
            crate::api::log_stderr(&format!(
                "trackex-hub: credential record not raised: {error}"
            ));
            // A pairing, revocation or rotation the record does not cover could come back after
            // a volume rollback, so it is not acknowledged. A rotation retried with the replaced
            // bearer re-derives the same successor and raises the record again.
            return held("the credential change could not be recorded independently");
        }
    }
    if is_receipt(&path) {
        response
            .headers_mut()
            .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    }
    if response.status().is_success() || response.status() == StatusCode::NOT_MODIFIED {
        response_metadata(&mut response, &admission.head());
    }
    drop(admission);
    response
}

/// `in_turn` says that the caller holds the request serial. Without it the unfinished revision a
/// pairing meets can be another request's own, so that one reason is not logged as a hold.
async fn pre_admit(
    gate: &RecoveryGate,
    api: &ApiState,
    headers: &HeaderMap,
    is_pair: bool,
    in_turn: bool,
) -> Result<PathBuf, ApiError> {
    // Only a recognised bearer can ask the gate to settle an interrupted revision.
    let database = gate.preflight(!is_pair).await.map_err(|reason| {
        if in_turn || reason != UNFINISHED_REVISION {
            gate.log_hold(&reason);
        }
        history_unavailable("history recovery proof is unavailable")
    })?;
    if value(headers, RECOVERY_OPT_IN) != Some("1") {
        return Err(history_unavailable(
            "client has not opted in to recovery-aware history",
        ));
    }
    if !is_pair {
        let bearer = crate::auth::bearer_from(headers).ok_or_else(ApiError::unauthorized)?;
        match gate.recognises(database.clone(), bearer, api.clock()).await {
            Some(true) => {}
            Some(false) => return Err(ApiError::unauthorized()),
            None => {
                gate.log_hold("the paired devices could not be read");
                return Err(history_unavailable("history recovery proof is unavailable"));
            }
        }
    }
    Ok(database)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_history_reads_are_admitted() {
        assert!(is_history_read(&Method::GET, "/v1/history/status"));
        assert!(is_history_read(
            &Method::GET,
            "/v1/history/deletions/delete-operation-1"
        ));
        assert!(!is_history_read(
            &Method::GET,
            "/v1/history/deletions/delete-operation-1/extra"
        ));
        assert!(is_history_read(&Method::GET, "/v1/days/2026-12-02"));
        assert!(is_history_read(&Method::GET, "/v1/tiles/4/3/2"));
        assert!(!is_history_read(&Method::POST, "/v1/pair"));
        assert!(!is_history_read(&Method::POST, "/v1/ingest/overland"));
        assert!(!is_history_read(&Method::GET, "/v1/days/2026-12-02/extra"));
        assert!(!is_history_read(&Method::GET, "/v1/device/rotate"));
        assert!(is_history_mutation(&Method::POST, "/v1/ingest/overland"));
        assert!(is_history_mutation(&Method::DELETE, "/v1/days/2026-12-02"));
        assert!(!is_history_mutation(&Method::POST, "/v1/pair"));
    }

    #[test]
    fn held_and_generation_changed_replies_are_uncacheable() {
        let unavailable = held("held");
        assert_eq!(unavailable.status(), StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(unavailable.headers()[header::CACHE_CONTROL], "no-store");
        let conflict = changed();
        assert_eq!(conflict.status(), StatusCode::CONFLICT);
        assert_eq!(conflict.headers()[header::CACHE_CONTROL], "no-store");
    }

    /// Health probes that give up while a proof is stuck leave that one proof behind, not a task each.
    #[tokio::test]
    async fn abandoned_readiness_checks_leave_only_the_shared_proof() {
        let missing = |name: &str| PathBuf::from("/nonexistent/trackex-readiness").join(name);
        let gate = RecoveryGate::new(
            missing("history.sqlite"),
            RecoveryConfig {
                authority: missing("authority"),
                journal: missing("journal"),
                deltas: missing("deltas"),
            },
        );
        let stuck = Arc::clone(&gate.inner.serial).lock_owned().await;
        for _ in 0..5 {
            let probe = tokio::time::timeout(Duration::from_millis(20), gate.ready());
            assert!(probe.await.is_err());
        }
        assert_eq!(Arc::strong_count(&gate.inner), 2, "the gate and one proof");
        drop(stuck);
        assert!(!gate.ready().await);
    }

    #[test]
    fn a_hold_is_logged_once_per_reason_and_once_when_it_ends() {
        let mut log = HoldLog::default();
        assert_eq!(log.proved(), None);
        assert!(log.held("root not private").is_some());
        assert!(log.held("authority held").is_some());
        for _ in 0..3 {
            assert_eq!(log.held("root not private"), None);
            assert_eq!(log.held("authority held"), None);
        }
        for n in 0..100 {
            let _ = log.held(&format!("reason {n}"));
        }
        assert_eq!(log.reasons.len(), MAX_HOLD_REASONS);
        assert!(log.proved().is_some());
        assert_eq!(log.proved(), None);
        assert!(log.held("root not private").is_some());
    }

    #[test]
    fn cursor_query_detection_decodes_only_parameter_names() {
        let uri = |query: &str| format!("/v1/days?{query}").parse::<Uri>().unwrap();
        assert!(query_has_cursor(&uri("cursor=abc")));
        assert!(query_has_cursor(&uri("from=2026-01-01&%63ursor=abc")));
        assert!(!query_has_cursor(&uri("from=cursor&other=1")));
        assert!(!query_has_cursor(&uri("Cursor=abc")));
    }

    #[test]
    fn revisions_are_canonical_and_bounded() {
        assert_eq!(canonical_revision("0"), Some(0));
        assert_eq!(canonical_revision("12"), Some(12));
        assert_eq!(canonical_revision("012"), None);
        assert_eq!(canonical_revision("+12"), None);
        assert_eq!(canonical_revision("9223372036854775808"), None);
    }

    #[test]
    fn security_headers_must_be_single_valued() {
        let mut headers = HeaderMap::new();
        headers.append(RECOVERY_ID, HeaderValue::from_static("identity-a"));
        assert_eq!(value(&headers, RECOVERY_ID), Some("identity-a"));
        headers.append(RECOVERY_ID, HeaderValue::from_static("identity-b"));
        assert_eq!(value(&headers, RECOVERY_ID), None);
    }
}
