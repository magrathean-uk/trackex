//! Offline admission and local witness publication. This module does not open routes.
//!
//! The caller must obtain `TrustedHead` from a current independent authority that survives
//! replacement of the database and journal. This type cannot prove its own freshness. The caller
//! must serialize admission with writers and journal publication, and keep that exclusion until
//! the admitted operation completes. The writer must publish a held tip to that authority before
//! making the prepare durable and keep it held until the SQLite and journal commits are durable.

#[cfg(unix)]
pub mod credentials;
#[cfg(unix)]
pub(crate) mod records;
#[cfg(unix)]
pub mod replay;
#[cfg(unix)]
pub mod witness;

#[cfg(all(test, unix))]
mod crash_tests;
#[cfg(all(test, unix))]
mod digest_tests;
#[cfg(all(test, unix))]
mod evidence_tests;
#[cfg(all(test, unix))]
mod journal_tests;
#[cfg(all(test, unix))]
mod lost_volume_tests;
#[cfg(all(test, unix))]
mod migrate_tests;
#[cfg(all(test, unix))]
mod reference_tests;

use rusqlite::{Connection, OptionalExtension, types::ValueRef};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TrustedHead {
    pub identity: String,
    pub generation: u64,
    pub revision: u64,
    pub committed_hash: String,
    /// The independently attested tip, including an outstanding prepare.
    pub journal_tip: String,
}

/// Version 1 has a committed genesis at revision zero, then a prepare and matching commit
/// for each consecutive revision. Each record links to its immediate predecessor. A prepare
/// whose SQLite commit never happened may instead be followed by an abort record, which restates
/// the predecessor revision and digest; the next prepare then reuses the aborted revision number.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Journal {
    pub version: u32,
    pub records: Vec<Record>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Record {
    pub identity: String,
    pub generation: u64,
    pub revision: u64,
    pub predecessor: Option<String>,
    pub digest: String,
    pub state: RecordState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub receipt: Option<ImportUndoReceipt>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deletion_receipt: Option<DeletionReceipt>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input_receipt: Option<InputReceipt>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub migration_receipt: Option<MigrationReceipt>,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PointKey {
    pub device_id: String,
    pub ts_ms: i64,
    pub source: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct InputReceipt {
    pub operation_id: String,
    pub request_digest: String,
    pub delta_digest: String,
    pub cutoff: u64,
    pub revision: u64,
    pub received: usize,
    pub added: usize,
    pub dropped_deleted: usize,
    pub breaks: usize,
    /// The paired device whose bearer submitted the batch. Only that device may list the operation
    /// as its own in an authorised day or area deletion. Absent on receipts written before it was
    /// recorded and on offline input, which no deletion may then claim.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub submitter: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DeletionReceipt {
    pub operation_id: String,
    pub request_digest: String,
    pub cutoff: u64,
    pub revision: u64,
    pub removed: Vec<PointKey>,
    pub suppressed: Vec<PointKey>,
    pub flags: Vec<UndoFlag>,
    /// The `purged_run` rows an area purge added (issue #270), so replay keeps breaking edges
    /// across the purged time runs. Absent on day deletions and on receipts written before runs
    /// were recorded.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub purged_runs: Vec<PurgedRun>,
}

/// The time span of one run of points an area purge removed from an install, with no coordinates.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PurgedRun {
    pub device_id: String,
    pub from_ms: i64,
    pub to_ms: i64,
}

/// An in-place schema upgrade of a managed database (`trackex-hub migrate`), witnessed as one
/// revision under the same identity and generation. It carries no operation ID.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MigrationReceipt {
    /// `PRAGMA user_version` before the revision.
    pub from: u32,
    /// `PRAGMA user_version` after the revision.
    pub to: u32,
    /// The migrations whose declared digest transform changed the logical digest, ascending.
    /// Empty when the logical history is unchanged, which the chain then enforces.
    pub transforms: Vec<u32>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ImportUndoReceipt {
    pub operation_id: String,
    pub source: String,
    pub run: String,
    pub requested: Vec<i64>,
    pub cutoff: u64,
    pub revision: u64,
    pub removed: Vec<i64>,
    pub suppressed: Vec<i64>,
    pub kept: Vec<i64>,
    pub flags: Vec<UndoFlag>,
}

/// Aggregate committed input receipt. Private replay hashes and point contents stay in the journal.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct InputReceiptSummary {
    pub recovery_id: String,
    pub operation_id: String,
    pub generation: u64,
    pub revision: u64,
    pub received: usize,
    pub added: usize,
    pub dropped_deleted: usize,
    pub breaks: usize,
}

/// A proved delete outcome with no point keys, coordinates or geometry in its public shape.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeletionReceiptSummary {
    pub identity: String,
    pub operation_id: String,
    pub generation: u64,
    pub revision: u64,
    pub removed: usize,
    pub suppressed: usize,
    pub kept: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct UndoFlag {
    pub device_id: String,
    pub ts_ms: i64,
    pub source: String,
    pub old_break: bool,
    pub old_keep: bool,
    pub new_break: bool,
    pub new_keep: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RecordState {
    Committed,
    Prepared,
    /// Settles an unacknowledged prepare without effect. It restates the predecessor's
    /// identity, generation, revision and digest, and carries no receipt.
    Aborted,
}

impl RecordState {
    /// A record that can be the settled head of a journal: a commit or an abort.
    pub fn is_settled(&self) -> bool {
        matches!(self, Self::Committed | Self::Aborted)
    }
}

/// The most points or keys one receipt may name. These limits belong to the journal format and not
/// to the HTTP routes: a hub that accepts smaller batches must still read every journal an earlier
/// one wrote, so they may be raised but never lowered.
const MAX_RECEIPT_POINTS: usize = 1000;
const MAX_RECEIPT_KEYS: usize = 1000;
/// The key times one receipt may name, in UTC milliseconds: the years 0 to 9999.
const RECEIPT_KEY_MILLIS: std::ops::RangeInclusive<i64> = -62_167_219_200_000..=253_402_300_799_999;

// A route that accepts more than the journal can hold would have its writes refused.
const _: () = assert!(crate::api::ingest::MAX_FEATURES <= MAX_RECEIPT_POINTS);
const _: () = assert!(crate::api::delete_keys::MAX_KEYS <= MAX_RECEIPT_KEYS);

/// The receipt of the one operation a record carries, by kind.
#[derive(Debug, Clone, Copy)]
pub(crate) enum Operation<'a> {
    Undo(&'a ImportUndoReceipt),
    Deletion(&'a DeletionReceipt),
    Input(&'a InputReceipt),
}

impl<'a> Operation<'a> {
    fn of(record: &'a Record) -> Option<Self> {
        if let Some(receipt) = &record.receipt {
            Some(Self::Undo(receipt))
        } else if let Some(receipt) = &record.deletion_receipt {
            Some(Self::Deletion(receipt))
        } else {
            record.input_receipt.as_ref().map(Self::Input)
        }
    }

    fn id(self) -> &'a str {
        match self {
            Self::Undo(receipt) => &receipt.operation_id,
            Self::Deletion(receipt) => &receipt.operation_id,
            Self::Input(receipt) => &receipt.operation_id,
        }
    }
}

/// The committed operation that used `id`, of whatever kind. A caller answers a retry only when
/// the kind and the request are its own; any other match is a reused operation ID.
#[cfg(unix)]
pub(crate) fn committed_operation<'a>(records: &'a [Record], id: &str) -> Option<Operation<'a>> {
    records
        .iter()
        .filter(|record| matches!(record.state, RecordState::Committed))
        .filter_map(Operation::of)
        .find(|operation| operation.id() == id)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Held {
    MissingTrustedHead,
    MissingJournal,
    MalformedJournal,
    InvalidChain,
    UnresolvedTail,
    HeadMismatch,
    MissingMarker,
    MarkerMismatch,
    StateMismatch,
    /// The database is exactly the committed state under the retired version 1 digest. This
    /// release does not prove version 1 histories; they need the offline re-enrolment
    /// ([`LEGACY_DIGEST_HELP`]).
    LegacyDigest,
    DatabaseError,
}

/// Whether a recovery error message reports [`Held::LegacyDigest`].
pub fn is_legacy_digest(message: &str) -> bool {
    message.contains("LegacyDigest")
}

/// The operator message for a history enrolled under the version 1 logical digest.
pub const LEGACY_DIGEST_HELP: &str = "the managed history was enrolled with the version 1 logical \
digest, which this release no longer proves, so the hub will not serve it. Stop the hub and run \
`trackex-hub recovery reenrol-v1` (see Managed recovery in docs/hub/maintenance.md)";

fn valid_hash(s: &str) -> bool {
    s.len() == 64
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Hashes a record's fixed-field JSON encoding, with a domain separator.
pub fn record_hash(record: &Record) -> String {
    let mut hash = Sha256::new();
    hash.update(b"trackex-recovery-record-v1\0");
    hash.update(serde_json::to_vec(record).expect("record serialization is infallible"));
    hex(&hash.finalize())
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Columns bound by the logical digest, per table. Each row is framed by its table tag and these
/// values only; SQLite row IDs, caches and authentication are deliberately excluded.
const POINT_COLUMNS: &[&str] = &[
    "device_id",
    "ts_ms",
    "utc_offset_min",
    "day",
    "lat",
    "lon",
    "altitude",
    "horizontal_accuracy",
    "speed",
    "course",
    "source",
    "event",
    "synthetic",
    "break_before",
    "keep",
    "import_run",
];
const DELETED_KEY_COLUMNS: &[&str] = &["device_id", "ts_ms", "source"];
const WATCH_GAP_COLUMNS: &[&str] = &["device_id", "t_ms"];
const PURGED_RUN_COLUMNS: &[&str] = &["device_id", "from_ms", "to_ms"];
/// `(tag, table, columns, required)`. An absent optional table hashes like an empty one, so an
/// older snapshot keeps its digest after an additive migration. Purged runs are history like Watch
/// gap markers: they hold no point payload but decide which edges are drawn, so a restore that
/// lost them would join fixes across a purged area.
const DIGEST_TABLES: [(u8, &str, &[&str], bool); 4] = [
    (1, "points", POINT_COLUMNS, true),
    (2, "deleted_keys", DELETED_KEY_COLUMNS, true),
    (3, "watch_privacy_gap", WATCH_GAP_COLUMNS, false),
    (4, "purged_run", PURGED_RUN_COLUMNS, false),
];
const MAX_DIGEST_COLUMNS: usize = 16;
const LANES: usize = 16;

/// Order-independent multiset hash of the logical history (version 2). Every row maps to a
/// 1024-bit vector derived from SHA-512 of its framed values; the state is the lane-wise sum
/// modulo 2^64. Adding or removing a row is therefore a constant-time update, so a writer can
/// derive the next digest from the rows its transaction changed instead of rescanning history.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct StateAccumulator([u64; LANES]);

impl StateAccumulator {
    fn apply(&mut self, lanes: &[u64; LANES], add: bool) {
        for (lane, value) in self.0.iter_mut().zip(lanes) {
            *lane = if add {
                lane.wrapping_add(*value)
            } else {
                lane.wrapping_sub(*value)
            };
        }
    }

    /// The 64-hex digest stored in the marker and journal records.
    pub fn digest(&self) -> String {
        let mut hash = Sha256::new();
        hash.update(b"trackex-recovery-state-v2\0");
        for lane in self.0 {
            hash.update(lane.to_be_bytes());
        }
        hex(&hash.finalize())
    }
}

fn frame_value(hash: &mut sha2::Sha512, value: ValueRef<'_>) {
    match value {
        ValueRef::Null => hash.update([0]),
        ValueRef::Integer(n) => {
            hash.update([1]);
            hash.update(n.to_be_bytes());
        }
        ValueRef::Real(n) => {
            hash.update([2]);
            hash.update(n.to_bits().to_be_bytes());
        }
        ValueRef::Text(s) => {
            hash.update([3]);
            hash.update((s.len() as u64).to_be_bytes());
            hash.update(s);
        }
        ValueRef::Blob(s) => {
            hash.update([4]);
            hash.update((s.len() as u64).to_be_bytes());
            hash.update(s);
        }
    }
}

/// Lanes for one row: columns `offset..offset + count` of `row`, framed with the table tag.
fn row_lanes(
    tag: u8,
    row: &rusqlite::Row<'_>,
    offset: usize,
    count: usize,
) -> rusqlite::Result<[u64; LANES]> {
    use sha2::Sha512;
    let mut hash = Sha512::new();
    hash.update(b"trackex-recovery-row-v2\0");
    hash.update([tag, count as u8]);
    for index in offset..offset + count {
        frame_value(&mut hash, row.get_ref(index)?);
    }
    let first = hash.finalize();
    let mut expand = Sha512::new();
    expand.update(b"trackex-recovery-row-v2-lanes\0");
    expand.update(&first[..]);
    let second = expand.finalize();
    let mut lanes = [0u64; LANES];
    for (index, chunk) in first
        .as_chunks::<8>()
        .0
        .iter()
        .chain(second.as_chunks::<8>().0.iter())
        .enumerate()
    {
        lanes[index] = u64::from_be_bytes(*chunk);
    }
    Ok(lanes)
}

fn table_exists(conn: &Connection, table: &str) -> rusqlite::Result<bool> {
    conn.query_row(
        "SELECT EXISTS (SELECT 1 FROM main.sqlite_schema WHERE type='table' AND name=?1)",
        [table],
        |row| row.get(0),
    )
}

static FULL_SCANS: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Full logical-history scans this process has run through [`state_accumulator`], for scale and
/// regression checks.
#[doc(hidden)]
pub fn full_scan_count() -> u64 {
    FULL_SCANS.load(std::sync::atomic::Ordering::Relaxed)
}

/// Full scan of the logical history. Callers that bind this to other database state must use the
/// same read transaction and serialize writers.
pub fn state_accumulator(conn: &Connection) -> rusqlite::Result<StateAccumulator> {
    FULL_SCANS.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let mut state = StateAccumulator::default();
    for (tag, table, columns, required) in DIGEST_TABLES {
        if !required && !table_exists(conn, table)? {
            continue;
        }
        let mut stmt = conn.prepare(&format!("SELECT {} FROM main.{table}", columns.join(", ")))?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            state.apply(&row_lanes(tag, row, 0, columns.len())?, true);
        }
    }
    Ok(state)
}

/// Digest a stable logical snapshot, including canonical keys, every point field, tombstones,
/// Watch privacy-gap markers and purged runs. Value types and lengths are framed per row and rows are combined
/// order-independently, so neither locale nor query plan affects the result. An empty optional
/// table preserves the digest of an older, otherwise equivalent snapshot.
pub fn logical_digest(conn: &Connection) -> rusqlite::Result<String> {
    state_accumulator(conn).map(|state| state.digest())
}

/// Records the logical rows one write transaction changes, through connection-local temporary
/// triggers, so the writer can update the digest without rescanning history. Begin and finish
/// inside the same transaction and on the connection that makes every change; a rollback also
/// removes the temporary triggers.
pub(crate) struct ChangeCapture {
    tables: Vec<(u8, &'static str, &'static [&'static str])>,
}

const CAPTURE_LOG: &str = "trackex_digest_log";

impl ChangeCapture {
    pub(crate) fn begin(conn: &Connection) -> rusqlite::Result<Self> {
        let mut tables = Vec::new();
        for (tag, table, columns, required) in DIGEST_TABLES {
            if required || table_exists(conn, table)? {
                tables.push((tag, table, columns));
            }
        }
        let capture = Self { tables };
        capture.drop_objects(conn)?;
        let slots: Vec<String> = (0..MAX_DIGEST_COLUMNS).map(|i| format!("c{i}")).collect();
        let mut sql = format!(
            "CREATE TEMP TABLE {CAPTURE_LOG} (seq INTEGER PRIMARY KEY, sign INTEGER NOT NULL, tag INTEGER NOT NULL, {});",
            slots.join(", ")
        );
        for (tag, table, columns) in &capture.tables {
            let names = slots[..columns.len()].join(", ");
            let values = |alias: &str| {
                columns
                    .iter()
                    .map(|column| format!("{alias}.{column}"))
                    .collect::<Vec<_>>()
                    .join(", ")
            };
            let insert = |sign: i8, alias: &str| {
                format!(
                    "INSERT INTO temp.{CAPTURE_LOG} (sign, tag, {names}) VALUES ({sign}, {tag}, {});",
                    values(alias)
                )
            };
            sql.push_str(&format!(
                "CREATE TEMP TRIGGER {CAPTURE_LOG}_{table}_insert AFTER INSERT ON main.{table} BEGIN {} END;\
                 CREATE TEMP TRIGGER {CAPTURE_LOG}_{table}_delete AFTER DELETE ON main.{table} BEGIN {} END;\
                 CREATE TEMP TRIGGER {CAPTURE_LOG}_{table}_update AFTER UPDATE ON main.{table} BEGIN {} {} END;",
                insert(1, "NEW"),
                insert(-1, "OLD"),
                insert(-1, "OLD"),
                insert(1, "NEW"),
            ));
        }
        conn.execute_batch(&sql)?;
        Ok(capture)
    }

    /// Apply the captured changes to `state` and remove the capture objects.
    pub(crate) fn finish(
        self,
        conn: &Connection,
        state: &mut StateAccumulator,
    ) -> rusqlite::Result<()> {
        {
            let mut stmt = conn.prepare(&format!(
                "SELECT sign, tag, {} FROM temp.{CAPTURE_LOG} ORDER BY seq",
                (0..MAX_DIGEST_COLUMNS)
                    .map(|i| format!("c{i}"))
                    .collect::<Vec<_>>()
                    .join(", ")
            ))?;
            let mut rows = stmt.query([])?;
            while let Some(row) = rows.next()? {
                let sign: i64 = row.get(0)?;
                let tag: u8 = row.get(1)?;
                let (_, _, columns) = self
                    .tables
                    .iter()
                    .find(|(candidate, _, _)| *candidate == tag)
                    .ok_or(rusqlite::Error::InvalidQuery)?;
                state.apply(&row_lanes(tag, row, 2, columns.len())?, sign > 0);
            }
        }
        self.drop_objects(conn)
    }

    fn drop_objects(&self, conn: &Connection) -> rusqlite::Result<()> {
        let mut sql = String::new();
        for (_, table, _, _) in DIGEST_TABLES {
            for event in ["insert", "delete", "update"] {
                sql.push_str(&format!(
                    "DROP TRIGGER IF EXISTS temp.{CAPTURE_LOG}_{table}_{event};"
                ));
            }
        }
        sql.push_str(&format!("DROP TABLE IF EXISTS temp.{CAPTURE_LOG};"));
        conn.execute_batch(&sql)
    }
}

/// Verify the entire journal against a separately retained current head.
pub fn verify_journal(
    trusted: Option<&TrustedHead>,
    journal: Option<&[u8]>,
) -> Result<Journal, Held> {
    verify_journal_tip(trusted, journal).map(|(journal, _)| journal)
}

/// The verified end of a journal chain: extending it checks only the appended records.
#[derive(Debug, Clone)]
pub(crate) struct ChainTip {
    last: Record,
    last_hash: String,
    operation_ids: std::collections::HashSet<String>,
    /// The schema version the last witnessed migration left, when one is in the chain and no
    /// restore activation follows it.
    schema: Option<u32>,
}

fn check_trusted(trusted: &TrustedHead) -> Result<(), Held> {
    if trusted.identity.is_empty()
        || !valid_hash(&trusted.committed_hash)
        || !valid_hash(&trusted.journal_tip)
    {
        return Err(Held::MalformedJournal);
    }
    if trusted.journal_tip != trusted.committed_hash {
        return Err(Held::UnresolvedTail);
    }
    Ok(())
}

/// [`verify_journal`], also returning the verified tip for later append-only verification.
pub(crate) fn verify_journal_tip(
    trusted: Option<&TrustedHead>,
    journal: Option<&[u8]>,
) -> Result<(Journal, ChainTip), Held> {
    let trusted = trusted.ok_or(Held::MissingTrustedHead)?;
    let bytes = journal.ok_or(Held::MissingJournal)?;
    let journal: Journal = serde_json::from_slice(bytes).map_err(|_| Held::MalformedJournal)?;
    if journal.version != 1 || journal.records.is_empty() {
        return Err(Held::MalformedJournal);
    }
    check_trusted(trusted)?;
    let mut tip = ChainTip::genesis(&journal.records[0], trusted)?;
    tip.extend(&journal.records[1..])?;
    tip.check_head(trusted)?;
    Ok((journal, tip))
}

impl ChainTip {
    fn genesis(genesis: &Record, trusted: &TrustedHead) -> Result<Self, Held> {
        if genesis.identity != trusted.identity
            || !valid_hash(&genesis.digest)
            || genesis.revision != 0
            || genesis.predecessor.is_some()
            || !matches!(genesis.state, RecordState::Committed)
        {
            return Err(Held::InvalidChain);
        }
        if genesis.receipt.is_some()
            || genesis.deletion_receipt.is_some()
            || genesis.input_receipt.is_some()
            || genesis.migration_receipt.is_some()
        {
            return Err(Held::InvalidChain);
        }
        Ok(Self {
            last: genesis.clone(),
            last_hash: record_hash(genesis),
            operation_ids: std::collections::HashSet::new(),
            schema: None,
        })
    }

    /// The last settled record (a commit or an abort), already verified.
    pub(crate) fn last(&self) -> &Record {
        &self.last
    }

    /// Continue from a verified settled tip: every record must form a prepare followed by its
    /// commit or abort.
    pub(crate) fn extend(&mut self, appended: &[Record]) -> Result<(), Held> {
        let mut records = appended.iter();
        while let Some(prepare) = records.next() {
            let last = &self.last;
            let generation_valid = prepare.generation == last.generation
                || last.generation.checked_add(1) == Some(prepare.generation);
            if !matches!(prepare.state, RecordState::Prepared)
                || prepare.identity != last.identity
                || !valid_hash(&prepare.digest)
                || last.revision.checked_add(1) != Some(prepare.revision)
                || !generation_valid
                || prepare.predecessor.as_deref() != Some(self.last_hash.as_str())
            {
                return Err(Held::InvalidChain);
            }
            if prepare.generation != last.generation
                && (prepare.digest != last.digest
                    || prepare.receipt.is_some()
                    || prepare.deletion_receipt.is_some()
                    || prepare.input_receipt.is_some()
                    || prepare.migration_receipt.is_some())
            {
                return Err(Held::InvalidChain);
            }
            if let Some(receipt) = &prepare.migration_receipt {
                // A schema upgrade keeps the logical history unless it declares the migrations
                // whose transform changed it, and it follows the previous witnessed upgrade.
                let declared_valid = receipt
                    .transforms
                    .iter()
                    .all(|v| receipt.from < *v && *v <= receipt.to)
                    && receipt.transforms.windows(2).all(|w| w[0] < w[1]);
                if prepare.receipt.is_some()
                    || prepare.deletion_receipt.is_some()
                    || prepare.input_receipt.is_some()
                    || receipt.from >= receipt.to
                    || !declared_valid
                    || (receipt.transforms.is_empty() && prepare.digest != last.digest)
                    || self.schema.is_some_and(|schema| schema != receipt.from)
                {
                    return Err(Held::InvalidChain);
                }
            }
            if let Some(receipt) = &prepare.receipt
                && (!crate::store::points::is_run_token(&receipt.operation_id)
                    || !crate::store::points::is_run_token(&receipt.run)
                    || !matches!(receipt.source.as_str(), "health" | "gpx" | "timeline")
                    || receipt.cutoff != last.revision
                    || receipt.revision != prepare.revision
                    || receipt.requested.is_empty()
                    || receipt.requested.len() > MAX_RECEIPT_KEYS
                    || !receipt
                        .requested
                        .iter()
                        .all(|ms| RECEIPT_KEY_MILLIS.contains(ms))
                    || !receipt.requested.windows(2).all(|w| w[0] < w[1])
                    || !self.operation_ids.insert(receipt.operation_id.clone()))
            {
                return Err(Held::InvalidChain);
            }
            if let Some(receipt) = &prepare.deletion_receipt
                && (prepare.receipt.is_some()
                    || !crate::store::points::is_run_token(&receipt.operation_id)
                    || !valid_hash(&receipt.request_digest)
                    || receipt.cutoff != last.revision
                    || receipt.revision != prepare.revision
                    || !self.operation_ids.insert(receipt.operation_id.clone()))
            {
                return Err(Held::InvalidChain);
            }
            if let Some(receipt) = &prepare.input_receipt
                && (prepare.receipt.is_some()
                    || prepare.deletion_receipt.is_some()
                    || !crate::store::points::is_run_token(&receipt.operation_id)
                    || !valid_hash(&receipt.request_digest)
                    || !valid_hash(&receipt.delta_digest)
                    || receipt.cutoff != last.revision
                    || receipt.revision != prepare.revision
                    || receipt.received > MAX_RECEIPT_POINTS
                    || receipt
                        .added
                        .checked_add(receipt.dropped_deleted)
                        .is_none_or(|n| n > receipt.received)
                    || receipt.breaks > receipt.received
                    || receipt
                        .submitter
                        .as_deref()
                        .is_some_and(|device| !crate::store::points::is_run_token(device))
                    || !self.operation_ids.insert(receipt.operation_id.clone()))
            {
                return Err(Held::InvalidChain);
            }
            let Some(commit) = records.next() else {
                return Err(Held::UnresolvedTail);
            };
            let prepare_hash = record_hash(prepare);
            match commit.state {
                RecordState::Committed => {
                    if commit.identity != prepare.identity
                        || commit.generation != prepare.generation
                        || commit.revision != prepare.revision
                        || commit.receipt != prepare.receipt
                        || commit.deletion_receipt != prepare.deletion_receipt
                        || commit.input_receipt != prepare.input_receipt
                        || commit.migration_receipt != prepare.migration_receipt
                        || commit.digest != prepare.digest
                        || commit.predecessor.as_deref() != Some(prepare_hash.as_str())
                    {
                        return Err(Held::InvalidChain);
                    }
                }
                RecordState::Aborted => {
                    // Only an ordinary revision can be aborted; the abort restates its predecessor.
                    if prepare.generation != last.generation
                        || commit.identity != last.identity
                        || commit.generation != last.generation
                        || commit.revision != last.revision
                        || commit.digest != last.digest
                        || commit.receipt.is_some()
                        || commit.deletion_receipt.is_some()
                        || commit.input_receipt.is_some()
                        || commit.migration_receipt.is_some()
                        || commit.predecessor.as_deref() != Some(prepare_hash.as_str())
                    {
                        return Err(Held::InvalidChain);
                    }
                    // The aborted operation never took effect, so its ID is free for the retry.
                    if let Some(operation) = Operation::of(prepare) {
                        self.operation_ids.remove(operation.id());
                    }
                }
                RecordState::Prepared => return Err(Held::InvalidChain),
            }
            if let (RecordState::Committed, Some(receipt)) =
                (&commit.state, &commit.migration_receipt)
            {
                self.schema = Some(receipt.to);
            }
            if commit.generation != self.last.generation {
                // A restore migrates its staged copy to the schema of the hub that made it, and an
                // activation carries no receipt that could say so.
                self.schema = None;
            }
            self.last = commit.clone();
            self.last_hash = record_hash(commit);
        }
        Ok(())
    }

    /// The verified tip must be exactly the separately trusted committed head.
    pub(crate) fn check_head(&self, trusted: &TrustedHead) -> Result<(), Held> {
        check_trusted(trusted)?;
        if trusted.revision != self.last.revision
            || trusted.generation != self.last.generation
            || self.last_hash != trusted.committed_hash
        {
            return Err(Held::HeadMismatch);
        }
        Ok(())
    }
}

/// Checks supplied journal bytes against a separately trusted head, then binds the marker and
/// logical state in one SQLite read transaction. No proof means held, including a missing table.
pub fn admit(
    conn: &mut Connection,
    trusted: Option<&TrustedHead>,
    journal: Option<&[u8]>,
) -> Result<TrustedHead, Held> {
    let trusted = trusted.ok_or(Held::MissingTrustedHead)?;
    let journal = verify_journal(Some(trusted), journal)?;
    let last = journal.records.last().ok_or(Held::InvalidChain)?;
    verify_binding(conn, last)?;
    Ok(trusted.clone())
}

/// Bind a database to a committed record already verified on an anchored journal.
pub(crate) fn verify_binding(conn: &mut Connection, record: &Record) -> Result<(), Held> {
    verify_binding_state(conn, record).map(|_| ())
}

/// [`verify_binding`] by a full scan, returning the proved state for incremental updates.
pub(crate) fn verify_binding_state(
    conn: &mut Connection,
    record: &Record,
) -> Result<StateAccumulator, Held> {
    let tx = conn.transaction().map_err(|_| Held::DatabaseError)?;
    check_marker(&tx, record)?;
    let state = scan_state(&tx, record)?;
    tx.commit().map_err(|_| Held::DatabaseError)?;
    Ok(state)
}

/// Full scan of the logical state, which must digest to `record`. A mismatch that is exactly the
/// record under the retired version 1 digest is reported as [`Held::LegacyDigest`] so the
/// operator gets the re-enrolment path instead of an unexplained hold; the extra scan runs only
/// on a mismatch.
pub(crate) fn scan_state(conn: &Connection, record: &Record) -> Result<StateAccumulator, Held> {
    let state = state_accumulator(conn).map_err(|_| Held::DatabaseError)?;
    if state.digest() == record.digest {
        return Ok(state);
    }
    if legacy_v1_digest(conn).map_err(|_| Held::DatabaseError)? == record.digest {
        return Err(Held::LegacyDigest);
    }
    Err(Held::StateMismatch)
}

/// The retired version 1 logical digest (ordered streaming SHA-256), kept only to recognise and
/// re-enrol a history enrolled before the version 2 multiset digest.
pub(crate) fn legacy_v1_digest(conn: &Connection) -> rusqlite::Result<String> {
    let mut hash = Sha256::new();
    hash.update(b"trackex-recovery-state-v1\0");
    for sql in [
        "SELECT device_id, ts_ms, utc_offset_min, day, lat, lon, altitude, horizontal_accuracy, speed, course, source, event, synthetic, break_before, keep, import_run FROM main.points ORDER BY device_id COLLATE BINARY, ts_ms, source COLLATE BINARY",
        "SELECT device_id, ts_ms, source FROM main.deleted_keys ORDER BY device_id COLLATE BINARY, ts_ms, source COLLATE BINARY",
    ] {
        hash.update(b"table\0");
        let mut stmt = conn.prepare(sql)?;
        let columns = stmt.column_count();
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            hash.update(b"row\0");
            for i in 0..columns {
                match row.get_ref(i)? {
                    ValueRef::Null => hash.update([0]),
                    ValueRef::Integer(n) => {
                        hash.update([1]);
                        hash.update(n.to_be_bytes());
                    }
                    ValueRef::Real(n) => {
                        hash.update([2]);
                        hash.update(n.to_bits().to_be_bytes());
                    }
                    ValueRef::Text(s) => {
                        hash.update([3]);
                        hash.update((s.len() as u64).to_be_bytes());
                        hash.update(s);
                    }
                    ValueRef::Blob(s) => {
                        hash.update([4]);
                        hash.update((s.len() as u64).to_be_bytes());
                        hash.update(s);
                    }
                }
            }
        }
    }
    if table_exists(conn, "watch_privacy_gap")? {
        let mut statement = conn.prepare(
            "SELECT device_id, t_ms FROM main.watch_privacy_gap ORDER BY device_id COLLATE BINARY, t_ms",
        )?;
        let mut rows = statement.query([])?;
        let mut first = true;
        while let Some(row) = rows.next()? {
            if first {
                hash.update(b"watch-privacy-gaps\0");
                first = false;
            }
            let device: String = row.get(0)?;
            let time: i64 = row.get(1)?;
            hash.update((device.len() as u64).to_be_bytes());
            hash.update(device.as_bytes());
            hash.update(time.to_be_bytes());
        }
    }
    Ok(hex(&hash.finalize()))
}

/// The persistent history change mark, read in the caller's transaction: the trigger-kept
/// `history_changes` counter (migration 13), which every insert, update or delete of a digested
/// row advances on any connection, and SQLite's schema cookie. `None` when the counter is missing
/// or the database's triggers differ in any way from the released schema (a dropped, added or
/// rewritten trigger); a cached proof is then never reused.
pub(crate) fn history_mark(conn: &Connection) -> Option<(i64, i64)> {
    static RELEASED: std::sync::OnceLock<Option<Vec<(String, String, String)>>> =
        std::sync::OnceLock::new();
    let released = RELEASED.get_or_init(|| {
        let mut reference = Connection::open_in_memory().ok()?;
        crate::store::migrations::migrate(&mut reference).ok()?;
        triggers(&reference).ok()
    });
    if released.as_ref()? != &triggers(conn).ok()? {
        return None;
    }
    let changes = conn
        .query_row(
            "SELECT changes FROM main.history_changes WHERE singleton = 1",
            [],
            |row| row.get(0),
        )
        .ok()?;
    let schema = conn
        .pragma_query_value(Some("main"), "schema_version", |row| row.get(0))
        .ok()?;
    Some((changes, schema))
}

fn triggers(conn: &Connection) -> rusqlite::Result<Vec<(String, String, String)>> {
    let mut stmt = conn.prepare(
        "SELECT name, tbl_name, sql FROM main.sqlite_schema WHERE type = 'trigger' ORDER BY name",
    )?;
    let rows = stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?;
    rows.collect()
}

/// The SQLite marker must name exactly the verified committed record.
pub(crate) fn check_marker(conn: &Connection, record: &Record) -> Result<(), Held> {
    let marker: Option<(String, i64, i64, String)> = conn
        .query_row(
            "SELECT identity, generation, revision, digest FROM recovery_state WHERE singleton = 1",
            [],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )
        .optional()
        .map_err(|_| Held::DatabaseError)?;
    let (identity, generation, revision, digest) = marker.ok_or(Held::MissingMarker)?;
    if identity != record.identity
        || u64::try_from(generation).ok() != Some(record.generation)
        || u64::try_from(revision).ok() != Some(record.revision)
        || digest != record.digest
    {
        return Err(Held::MarkerMismatch);
    }
    Ok(())
}
