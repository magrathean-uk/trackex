//! Interface 5: `POST /v1/points/delete-keys`, the undo of one import (DEC-058).
//!
//! The body names one import source, the import run token and up to [`MAX_KEYS`] timestamps; the
//! keys are (`import`, timestamp, source), so the request carries no coordinates and can only
//! ever reach imported points. In one transaction, per key: a stored row whose `import_run` equals
//! the run is removed and the key tombstoned in `deleted_keys`; a key with no stored row is
//! tombstoned (so a batch still on its way is dropped when it lands); a stored row with another
//! token or none is left alone, with no tombstone, and counted as kept (DEC-060). Every new
//! tombstone clears the geometry and summary of each local day holding a point of the source
//! within 600 s on both sides of it (`geometry::days_spanning`; with mixed UTC offsets near
//! midnight that day can lie apart from the key's neighbours), since the line is broken across it
//! when drawn (`geo::gaps`). It then sets `break_before` on every
//! remaining point that followed a removed point in its source sequence (the neighbour relation of
//! `delete.rs`) and clears the cached geometry of every day that changed, taken from the stored
//! rows. `day_index` follows through its triggers.

use std::collections::{BTreeSet, HashSet};

use axum::Json;
use axum::body::Body;
use axum::extract::{Extension, State};
use axum::http::{HeaderMap, StatusCode};
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde::{Deserialize, Serialize};

use super::ingest::{BODY_LIMIT, parse_timestamp};
use super::{ApiError, ApiState, log_stderr, recovery_gate};
use crate::store::StoreError;
use crate::store::geometry;
use crate::store::points::{IMPORT_DEVICE_ID, Source, is_run_token};
use crate::store::tiles;

/// Most timestamps in one request (the ingest batch limit).
pub const MAX_KEYS: usize = 1000;

/// The parser accepts four-digit UTC years, including year zero.
pub(crate) fn valid_utc_key_millis(ms: i64) -> bool {
    (-62_167_219_200_000..=253_402_300_799_999).contains(&ms)
}

/// A validated `delete-keys.schema.json` body: one import source, the run token and its keys in
/// UTC ms.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KeySet {
    pub source: Source,
    pub run: String,
    pub ts_ms: Vec<i64>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct KeysBody {
    source: String,
    run: String,
    timestamps: Vec<String>,
}

/// The reply: rows removed, and named keys whose stored row belongs to another run (or none).
#[derive(Serialize)]
pub struct KeysReply {
    pub deleted: usize,
    pub kept: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    receipt_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    applied_revision: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    suppressed: Option<usize>,
}

/// `POST /v1/points/delete-keys` with `{"source","run","timestamps"}`, on a hub with managed
/// recovery: a request without its admission is refused before the body is read. A plain hub
/// routes to `delete::legacy_keys`, which checks the grant inside the delete transaction.
pub async fn keys(
    State(state): State<ApiState>,
    Extension(admission): Extension<std::sync::Arc<recovery_gate::ManagedAdmission>>,
    headers: HeaderMap,
    body: Body,
) -> Result<Json<KeysReply>, ApiError> {
    let bytes = axum::body::to_bytes(body, BODY_LIMIT).await.map_err(|_| {
        ApiError::new(
            StatusCode::PAYLOAD_TOO_LARGE,
            "payload_too_large",
            format!("body above {BODY_LIMIT} bytes"),
        )
    })?;
    let set = parse_keys(&bytes)?;
    let operation_id = recovery_gate::operation_id(&headers).ok_or_else(|| {
        ApiError::new(
            StatusCode::SERVICE_UNAVAILABLE,
            "history_unavailable",
            "a stable operation ID is required for this mutation",
        )
    })?;
    let receipt = state
        .with_recovery_store(admission, move |store, witness, head| {
            let receipt = witness
                .import_undo(store.conn_mut(), &operation_id, &set)
                .map_err(ApiError::recovery)?;
            *head = witness.read(store.conn_mut()).map_err(ApiError::recovery)?;
            crate::store::truncate_wal(store.conn());
            Ok(receipt)
        })
        .await?;
    let (deleted, kept) = (receipt.removed.len(), receipt.kept.len());
    state.nudge_warmer(Vec::new());
    log_stderr(&format!(
        "trackex-hub: delete keys deleted={deleted} kept={kept}"
    ));
    Ok(Json(KeysReply {
        deleted,
        kept,
        receipt_id: Some(receipt.operation_id),
        applied_revision: Some(receipt.revision),
        suppressed: Some(receipt.suppressed.len()),
    }))
}

/// Parses and validates a delete-keys body; anything that fails the schema is 400 `invalid_body`.
pub fn parse_keys(bytes: &[u8]) -> Result<KeySet, ApiError> {
    // A positional array would decode into the struct; the schema says object.
    if bytes.iter().find(|b| !b.is_ascii_whitespace()) != Some(&b'{') {
        return Err(ApiError::invalid_body("body must be a JSON object"));
    }
    let Json(b) =
        Json::<KeysBody>::from_bytes(bytes).map_err(|e| ApiError::invalid_body(e.body_text()))?;
    let source = match b.source.as_str() {
        "health" => Source::Health,
        "gpx" => Source::Gpx,
        "timeline" => Source::Timeline,
        other => {
            return Err(ApiError::invalid_body(format!(
                "source {other:?} is not an import source"
            )));
        }
    };
    if !is_run_token(&b.run) {
        return Err(ApiError::invalid_body(
            "run must be 1 to 64 letters, digits or hyphens",
        ));
    }
    if b.timestamps.is_empty() || b.timestamps.len() > MAX_KEYS {
        return Err(ApiError::invalid_body(format!(
            "timestamps must hold 1 to {MAX_KEYS} entries"
        )));
    }
    let ts_ms = b
        .timestamps
        .iter()
        .enumerate()
        .map(|(i, t)| {
            if !is_utc_ms(t) {
                return Err(ApiError::invalid_body(format!(
                    "timestamps[{i}] is not a UTC time with Z and at most milliseconds"
                )));
            }
            parse_timestamp(t)
                .map(|(ms, _)| ms)
                .map_err(|m| ApiError::invalid_body(format!("timestamps[{i}]: {m}")))
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(KeySet {
        source,
        run: b.run,
        ts_ms,
    })
}

/// The `utc_timestamp` shape: `YYYY-MM-DDThh:mm:ss`, an optional fraction of one to three
/// digits, then `Z` (the date and time themselves are checked by `parse_timestamp`).
fn is_utc_ms(t: &str) -> bool {
    let b = t.as_bytes();
    if b.len() < 20 || b.len() > 24 || b[10] != b'T' || b[b.len() - 1] != b'Z' {
        return false;
    }
    match b.len() {
        20 => true,
        21 => false,
        n => b[19] == b'.' && b[20..n - 1].iter().all(u8::is_ascii_digit),
    }
}

/// Applies the run-scoped undo (see the module docs); returns (points removed, keys kept).
pub fn delete_keys(conn: &mut Connection, set: &KeySet) -> Result<(usize, usize), StoreError> {
    let tx = conn.transaction()?;
    let effects = delete_keys_tx(&tx, set)?;
    tx.commit()?;
    Ok((effects.removed.len(), effects.kept.len()))
}

/// Coordinate-free effects of applying an import undo in the caller's transaction.
pub(crate) struct UndoEffects {
    pub removed: Vec<i64>,
    pub suppressed: Vec<i64>,
    pub kept: Vec<i64>,
    pub flags: Vec<crate::recovery::UndoFlag>,
}

pub(crate) fn delete_keys_tx(
    tx: &Transaction<'_>,
    set: &KeySet,
) -> Result<UndoEffects, StoreError> {
    let source = set.source.as_str();
    let wanted: BTreeSet<i64> = set.ts_ms.iter().copied().collect();
    let mut removed: HashSet<i64> = HashSet::new();
    let mut days: BTreeSet<String> = BTreeSet::new();
    let mut kept = Vec::new();
    let mut removed_keys = Vec::new();
    let mut flags = Vec::new();
    // Keys tombstoned now: a day with points on both sides of one is split when drawn.
    let mut tombstoned: Vec<i64> = Vec::new();
    let mut suppressed = Vec::new();
    {
        let mut find = tx.prepare(
            "SELECT id, day, import_run FROM points
             WHERE device_id = ?1 AND ts_ms = ?2 AND source = ?3",
        )?;
        let mut key = tx.prepare(
            "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES (?1, ?2, ?3)
             ON CONFLICT DO NOTHING",
        )?;
        for ts in &wanted {
            let row: Option<(i64, String, Option<String>)> = find
                .query_row(params![IMPORT_DEVICE_ID, ts, source], |r| {
                    Ok((r.get(0)?, r.get(1)?, r.get(2)?))
                })
                .optional()?;
            match row {
                Some((id, day, run)) if run.as_deref() == Some(set.run.as_str()) => {
                    if key.execute(params![IMPORT_DEVICE_ID, ts, source])? > 0 {
                        suppressed.push(*ts);
                    }
                    tombstoned.push(*ts);
                    removed.insert(id);
                    removed_keys.push(*ts);
                    days.insert(day);
                }
                Some(_) => kept.push(*ts),
                None => {
                    if key.execute(params![IMPORT_DEVICE_ID, ts, source])? > 0 {
                        tombstoned.push(*ts);
                        suppressed.push(*ts);
                    }
                }
            }
        }
    }
    if !removed.is_empty() {
        let breaks = breaks_after(tx, source, &wanted, &removed)?;
        let mut brk = tx.prepare(
            "UPDATE points SET break_before = 1 WHERE id = ?1 AND break_before = 0
             RETURNING device_id, ts_ms, source, keep",
        )?;
        for (id, day) in breaks {
            let flag = brk.query_row([id], |r| {
                let keep = r.get(3)?;
                Ok(crate::recovery::UndoFlag {
                    device_id: r.get(0)?,
                    ts_ms: r.get(1)?,
                    source: r.get(2)?,
                    old_break: false,
                    old_keep: keep,
                    new_break: true,
                    new_keep: keep,
                })
            })?;
            flags.push(flag);
            days.insert(day);
        }
        let mut del = tx.prepare("DELETE FROM points WHERE id = ?1")?;
        for id in &removed {
            del.execute(params![id])?;
        }
    }
    for day in &days {
        geometry::clear_day(tx, day)?;
    }
    tiles::retake_bounds_batch(tx, days.iter().map(String::as_str))?;
    // `wanted` is ascending, so `tombstoned` is too. Read after the removal: only the remaining
    // points of a day are drawn.
    let touched = geometry::days_spanning(tx, source, &tombstoned)?;
    for day in touched.difference(&days) {
        geometry::clear_day(tx, day)?;
        geometry::bump_generation(tx, day)?;
    }
    flags.sort_by(|a, b| {
        (&a.device_id, a.ts_ms, &a.source).cmp(&(&b.device_id, b.ts_ms, &b.source))
    });
    Ok(UndoEffects {
        removed: removed_keys,
        suppressed,
        kept,
        flags,
    })
}

/// The remaining points of `source` that directly follow a removed point in the source sequence
/// (`ts_ms`, then device) and have no break yet, with their days. Each named key is sought on its
/// own and read on only to the first remaining point after it, so widely spaced keys never walk
/// the history between them.
fn breaks_after(
    conn: &Connection,
    source: &str,
    wanted: &BTreeSet<i64>,
    removed: &HashSet<i64>,
) -> Result<Vec<(i64, String)>, StoreError> {
    Ok(breaks_after_counted(conn, source, wanted, removed)?.0)
}

/// As [`breaks_after`], with the number of rows it read.
fn breaks_after_counted(
    conn: &Connection,
    source: &str,
    wanted: &BTreeSet<i64>,
    removed: &HashSet<i64>,
) -> Result<(Vec<(i64, String)>, usize), StoreError> {
    let mut stmt = conn.prepare_cached(
        "SELECT id, ts_ms, day, break_before FROM points
         WHERE source = ?1 AND ts_ms >= ?2 ORDER BY ts_ms, device_id",
    )?;
    let mut out = std::collections::BTreeMap::new();
    let mut read = 0;
    // Where the last walk stopped: a key before it was read through already, so a run of
    // adjacent undone keys is walked once, not once per key.
    let mut walked_to = i64::MIN;
    for &key in wanted {
        if key < walked_to {
            continue;
        }
        let mut rows = stmt.query(params![source, key])?;
        let mut after_removed = false;
        while let Some(r) = rows.next()? {
            read += 1;
            let id: i64 = r.get(0)?;
            walked_to = r.get(1)?;
            if removed.contains(&id) {
                after_removed = true;
                continue;
            }
            if after_removed {
                let break_before: bool = r.get(3)?;
                if !break_before {
                    out.insert(id, r.get(2)?);
                }
                break;
            }
            // Rows of the key's own instant that sort before its point precede it.
            if r.get::<_, i64>(1)? > key {
                break;
            }
        }
    }
    Ok((out.into_iter().collect(), read))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn delete_keys_body_rules() {
        let min = parse_timestamp("0000-01-01T00:00:00Z").unwrap().0;
        let max = parse_timestamp("9999-12-31T23:59:59.999Z").unwrap().0;
        assert!(valid_utc_key_millis(min));
        assert!(valid_utc_key_millis(max));
        assert!(!valid_utc_key_millis(min - 1));
        assert!(!valid_utc_key_millis(max + 1));
        let ok =
            parse_keys(br#"{"source":"gpx","run":"R1","timestamps":["2026-06-14T07:00:00.250Z"]}"#)
                .unwrap();
        assert_eq!(ok.source, Source::Gpx);
        assert_eq!(ok.run, "R1");
        let ws = parse_keys(
            b"\n {\"source\":\"gpx\",\"run\":\"R1\",\"timestamps\":[\"2026-06-14T07:00:00Z\"]}",
        );
        assert!(ws.is_ok());
        assert_eq!(ok.ts_ms, [1_781_420_400_250]);
        let code = |b: &[u8]| parse_keys(b).unwrap_err().code;
        for body in [
            br#"{"source":"phone","run":"R1","timestamps":["2026-06-14T07:00:00Z"]}"#.as_slice(),
            br#"{"source":"overland","run":"R1","timestamps":["2026-06-14T07:00:00Z"]}"#,
            br#"{"source":"gpx","run":"R1","timestamps":[]}"#,
            br#"{"source":"gpx"}"#,
            br#"{"timestamps":["2026-06-14T07:00:00Z"]}"#,
            br#"{"source":"gpx","run":"R1","timestamps":["2026-06-14 07:00:00"]}"#,
            br#"{"source":"gpx","run":"R1","timestamps":[1781420400000]}"#,
            br#"{"source":"gpx","run":"R1","timestamps":["2026-06-14T08:00:00+01:00"]}"#,
            br#"{"source":"gpx","run":"R1","timestamps":["2026-06-14T07:00:00.2500Z"]}"#,
            br#"{"source":"gpx","run":"R1","timestamps":["2026-06-14T07:00:00.Z"]}"#,
            br#"{"source":"gpx","run":"R1","timestamps":["2026-06-31T07:00:00Z"]}"#,
            br#"{"source":"gpx","run":"R1","timestamps":["2026-06-14T07:00:00Z"],"lat":50}"#,
            br#"["gpx",["2026-06-14T07:00:00Z"]]"#,
            br#"["gpx","R1",["2026-06-14T07:00:00Z"]]"#,
            br#"{"source":"gpx","run":"R1","timestamps":["2026-06-14t07:00:00Z"]}"#,
            br#"{"source":"gpx","run":"R1","timestamps":["2026-06-14T07:00:00z"]}"#,
            br#"{"source":"gpx","timestamps":["2026-06-14T07:00:00Z"]}"#,
            br#"{"source":"gpx","run":"","timestamps":["2026-06-14T07:00:00Z"]}"#,
            br#"{"source":"gpx","run":"a b","timestamps":["2026-06-14T07:00:00Z"]}"#,
            br#"{"source":"gpx","run":7,"timestamps":["2026-06-14T07:00:00Z"]}"#,
            br#"{"source":"gpx","source":"gpx","run":"R1","timestamps":["2026-06-14T07:00:00Z"]}"#,
        ] {
            assert_eq!(
                code(body),
                "invalid_body",
                "{}",
                String::from_utf8_lossy(body)
            );
        }
        let many: Vec<String> = (0..=MAX_KEYS)
            .map(|i| format!("\"2026-06-14T07:00:{:02}.{:03}Z\"", i / 1000, i % 1000))
            .collect();
        let body = format!(
            r#"{{"source":"gpx","run":"R1","timestamps":[{}]}}"#,
            many.join(",")
        );
        assert_eq!(code(body.as_bytes()), "invalid_body");
    }

    /// Issue #131: `keys` has no unmanaged branch. Mounted without the managed gate it refuses
    /// the request and leaves the named point and the tombstones alone.
    #[tokio::test]
    async fn delete_keys_handler_refuses_a_request_without_managed_admission() {
        use tower::ServiceExt;

        let dir =
            std::env::temp_dir().join(format!("trackex-undo-unadmitted-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("hub.sqlite");
        let mut store = crate::store::Store::open(&path).unwrap();
        let tx = store.conn_mut().transaction().unwrap();
        let point = crate::store::points::NewPoint {
            device_id: IMPORT_DEVICE_ID.into(),
            ts_ms: 1_781_420_400_000,
            utc_offset_min: 0,
            lat: 50.0,
            lon: 10.0,
            altitude: None,
            horizontal_accuracy: 5.0,
            speed: 1.0,
            course: -1.0,
            source: Source::Gpx,
            event: None,
            synthetic: false,
            break_before: false,
            keep: false,
            import_run: Some("R1".into()),
        };
        crate::store::points::insert_point(&tx, &point).unwrap();
        tx.commit().unwrap();

        let app = axum::Router::new()
            .route("/", axum::routing::post(keys))
            .with_state(ApiState::with_clock(
                path.clone(),
                std::sync::Arc::new(|| 0),
            ));
        let request = axum::http::Request::post("/")
            .header("Trackex-Operation-Id", "undo-1")
            .body(Body::from(
                r#"{"source":"gpx","run":"R1","timestamps":["2026-06-14T07:00:00Z"]}"#,
            ))
            .unwrap();
        let response = app.oneshot(request).await.unwrap();
        assert_eq!(response.status(), StatusCode::INTERNAL_SERVER_ERROR);
        let rows = |table: &str| -> i64 {
            store
                .conn()
                .query_row(&format!("SELECT count(*) FROM {table}"), [], |r| r.get(0))
                .unwrap()
        };
        assert_eq!((rows("points"), rows("deleted_keys")), (1, 0));
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Issue #116: two undone keys a year apart with a long history of the source between them.
    /// Finding the points after them reads only the rows next to each key.
    #[test]
    fn delete_keys_successors_read_only_rows_next_to_each_key() {
        let dir = std::env::temp_dir().join(format!("trackex-undo-span-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut store = crate::store::Store::open(&dir.join("hub.sqlite")).unwrap();
        let t0 = 1_781_420_400_000_i64;
        let year = 365 * 86_400_000_i64;
        let tx = store.conn_mut().transaction().unwrap();
        let mut ids = Vec::new();
        for ts in [t0, t0 + 10_000, t0 + year, t0 + year + 10_000]
            .into_iter()
            .chain((1..=2_000).map(|i| t0 + i * 3_600_000))
        {
            let p = crate::store::points::NewPoint {
                device_id: IMPORT_DEVICE_ID.into(),
                ts_ms: ts,
                utc_offset_min: 0,
                lat: 50.0,
                lon: 10.0,
                altitude: None,
                horizontal_accuracy: 5.0,
                speed: 1.0,
                course: -1.0,
                source: Source::Gpx,
                event: None,
                synthetic: false,
                break_before: false,
                keep: false,
                import_run: None,
            };
            crate::store::points::insert_point(&tx, &p).unwrap();
            ids.push(tx.last_insert_rowid());
        }
        tx.commit().unwrap();
        let wanted: BTreeSet<i64> = [t0, t0 + year].into();
        let removed: HashSet<i64> = [ids[0], ids[2]].into();
        let (breaks, read) = breaks_after_counted(store.conn(), "gpx", &wanted, &removed).unwrap();
        let after: Vec<i64> = breaks.iter().map(|b| b.0).collect();
        assert_eq!(after, [ids[1], ids[3]]);
        assert!(read <= 4, "{read} rows read");
        // A whole run undone (the usual case): the hourly points 1 to 1,999 are walked once.
        let wanted: BTreeSet<i64> = (1..2_000).map(|i| t0 + i * 3_600_000).collect();
        let removed: HashSet<i64> = ids[4..4 + 1_999].iter().copied().collect();
        let (breaks, read) = breaks_after_counted(store.conn(), "gpx", &wanted, &removed).unwrap();
        let after: Vec<i64> = breaks.iter().map(|b| b.0).collect();
        assert_eq!(after, [ids[4 + 1_999]]);
        assert!(read <= 2_001, "{read} rows read");
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
