//! Interface 5: `POST /v1/points/delete-keys`, the undo of one import (DEC-058).
//!
//! The body names one import source, the import run token and up to [`MAX_KEYS`] timestamps; the
//! keys are (`import`, timestamp, source), so the request carries no coordinates and can only
//! ever reach imported points. In one transaction, per key: a stored row whose `import_run` equals
//! the run is removed and the key tombstoned in `deleted_keys`; a key with no stored row is
//! tombstoned (so a batch still on its way is dropped when it lands); a stored row with another
//! token or none is left alone, with no tombstone, and counted as kept (DEC-060). A tombstone with no
//! stored row clears the geometry and summary of the days holding the previous and the next stored
//! point of the source (with mixed UTC offsets near midnight they can differ, and the pair it splits
//! can lie on either), since the line is broken across it when drawn (`geo::gaps`). It then sets `break_before` on every
//! remaining point that followed a removed point in its source sequence (the neighbour relation of
//! `delete.rs`) and clears the cached geometry of every day that changed, taken from the stored
//! rows. `day_index` follows through its triggers.

use std::collections::{BTreeSet, HashSet};

use axum::Json;
use axum::body::Body;
use axum::extract::State;
use axum::http::StatusCode;
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};

use super::ingest::{BODY_LIMIT, parse_timestamp};
use super::{ApiError, ApiState, log_stderr};
use crate::store::StoreError;
use crate::store::geometry;
use crate::store::points::{IMPORT_DEVICE_ID, Source, is_run_token};

/// Most timestamps in one request (the ingest batch limit).
pub const MAX_KEYS: usize = 1000;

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
}

/// `POST /v1/points/delete-keys` with `{"source","run","timestamps"}`.
pub async fn keys(State(state): State<ApiState>, body: Body) -> Result<Json<KeysReply>, ApiError> {
    let bytes = axum::body::to_bytes(body, BODY_LIMIT).await.map_err(|_| {
        ApiError::new(
            StatusCode::PAYLOAD_TOO_LARGE,
            "payload_too_large",
            format!("body above {BODY_LIMIT} bytes"),
        )
    })?;
    let set = parse_keys(&bytes)?;
    let (deleted, kept) = state
        .with_store(move |store| delete_keys(store.conn_mut(), &set))
        .await?;
    log_stderr(&format!(
        "trackex-hub: delete keys deleted={deleted} kept={kept}"
    ));
    Ok(Json(KeysReply { deleted, kept }))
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
    let source = set.source.as_str();
    let wanted: BTreeSet<i64> = set.ts_ms.iter().copied().collect();
    let tx = conn.transaction()?;
    let mut removed: HashSet<i64> = HashSet::new();
    let mut days: BTreeSet<String> = BTreeSet::new();
    let mut kept = 0;
    // Days that only gained a tombstone between stored points: their cached geometry and summary
    // are stale although no row of theirs changed.
    let mut touched: BTreeSet<String> = BTreeSet::new();
    {
        let mut find = tx.prepare(
            "SELECT id, day, import_run FROM points
             WHERE device_id = ?1 AND ts_ms = ?2 AND source = ?3",
        )?;
        let mut next_day = tx.prepare(
            "SELECT day FROM points WHERE source = ?1 AND ts_ms > ?2 ORDER BY ts_ms LIMIT 1",
        )?;
        let mut previous_day = tx.prepare(
            "SELECT day FROM points WHERE source = ?1 AND ts_ms < ?2 ORDER BY ts_ms DESC LIMIT 1",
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
                    key.execute(params![IMPORT_DEVICE_ID, ts, source])?;
                    removed.insert(id);
                    days.insert(day);
                }
                Some(_) => kept += 1,
                None => {
                    // A tombstone alone can split a stored pair (the break is derived when
                    // geometry is drawn): the pair spans the previous and the next stored point of
                    // the source, which can lie on different local days.
                    if key.execute(params![IMPORT_DEVICE_ID, ts, source])? > 0 {
                        for neighbour in [&mut previous_day, &mut next_day] {
                            if let Some(day) = neighbour
                                .query_row(params![source, ts], |r| r.get(0))
                                .optional()?
                            {
                                touched.insert(day);
                            }
                        }
                    }
                }
            }
        }
    }
    if !removed.is_empty() {
        let breaks = breaks_after(&tx, source, &wanted, &removed)?;
        let mut brk = tx.prepare("UPDATE points SET break_before = 1 WHERE id = ?1")?;
        for (id, day) in breaks {
            brk.execute(params![id])?;
            days.insert(day);
        }
        let mut del = tx.prepare("DELETE FROM points WHERE id = ?1")?;
        for id in &removed {
            del.execute(params![id])?;
        }
    }
    for day in &days {
        geometry::clear_day(&tx, day)?;
    }
    for day in touched.difference(&days) {
        geometry::clear_day(&tx, day)?;
        geometry::bump_generation(&tx, day)?;
    }
    tx.commit()?;
    Ok((removed.len(), kept))
}

/// The remaining points of `source` that directly follow a removed point in the source sequence
/// (`ts_ms`, then device) and have no break yet, with their days. The scan starts at the earliest
/// named key and stops at the first remaining point after the latest one.
fn breaks_after(
    conn: &Connection,
    source: &str,
    wanted: &BTreeSet<i64>,
    removed: &HashSet<i64>,
) -> Result<Vec<(i64, String)>, StoreError> {
    let (Some(first), Some(last)) = (wanted.first(), wanted.last()) else {
        return Ok(Vec::new());
    };
    let mut stmt = conn.prepare(
        "SELECT id, ts_ms, day, break_before FROM points
         WHERE source = ?1 AND ts_ms >= ?2 ORDER BY ts_ms, device_id",
    )?;
    let mut rows = stmt.query(params![source, first])?;
    let mut out = Vec::new();
    let mut removed_before = false;
    while let Some(r) = rows.next()? {
        let id: i64 = r.get(0)?;
        let ts: i64 = r.get(1)?;
        if removed.contains(&id) {
            removed_before = true;
            continue;
        }
        let break_before: bool = r.get(3)?;
        if removed_before && !break_before {
            out.push((id, r.get(2)?));
        }
        removed_before = false;
        if ts > *last {
            break;
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn delete_keys_body_rules() {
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
}
