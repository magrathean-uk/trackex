//! Interface 5: `DELETE /v1/days/{date}` and `POST /v1/points/delete-area`.
//!
//! Both run in one transaction: they remove the matching points, record each removed point's
//! idempotency key (device, timestamp, source; no coordinates) in `deleted_keys` so ingest never
//! recreates it, set `break_before` on every remaining point that followed a removed point in its
//! source sequence, and rebuild the geometry and take the bounds of every day that changed; every
//! other local day a new tombstone falls inside (any UTC offset) has its geometry cleared and its
//! generation raised. Delete-area also sets
//! `break_before` where a remaining raw edge crosses the circle and `keep` per interface 3 rule 5
//! against the circle. The circle itself is never stored or logged.
//!
//! The neighbour relation is the one of `tools/contract/reference.py`: points grouped by source
//! across all days and devices, each group in (timestamp, device) order.

use std::collections::{BTreeMap, BTreeSet};

use axum::Json;
use axum::body::Body;
use axum::extract::rejection::PathRejection;
use axum::extract::{Path, State};
use axum::http::StatusCode;
use rusqlite::{Connection, params};
use serde::{Deserialize, Serialize};

use super::ingest::BODY_LIMIT;
use super::{ApiError, ApiState, log_stderr};
use crate::geo::day::rebuild_day;
use crate::geo::{KEEP_MARGIN_M, edge_circle_gap, parse_date};
use crate::store::{StoreError, geometry, tiles};

/// Smallest accepted delete-area radius, metres.
pub const MIN_RADIUS_M: f64 = 10.0;
/// Largest accepted delete-area radius, metres.
pub const MAX_RADIUS_M: f64 = 5000.0;

/// The only success reply.
#[derive(Debug, Serialize)]
pub struct Deleted {
    pub deleted: usize,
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
) -> Result<Json<Deleted>, ApiError> {
    let Ok(Path(date)) = path else {
        return Err(invalid_date());
    };
    if parse_date(&date).is_none() {
        return Err(invalid_date());
    }
    let deleted = state
        .with_store(move |store| delete_day(store.conn_mut(), &date))
        .await?;
    state.nudge_warmer(Vec::new());
    log_stderr(&format!("trackex-hub: delete day deleted={deleted}"));
    Ok(Json(Deleted { deleted }))
}

/// `POST /v1/points/delete-area` with `{"lat","lon","radius_m"}`.
pub async fn area(State(state): State<ApiState>, body: Body) -> Result<Json<Deleted>, ApiError> {
    let bytes = axum::body::to_bytes(body, BODY_LIMIT).await.map_err(|_| {
        ApiError::new(
            StatusCode::PAYLOAD_TOO_LARGE,
            "payload_too_large",
            format!("body above {BODY_LIMIT} bytes"),
        )
    })?;
    let circle = parse_circle(&bytes)?;
    let deleted = state
        .with_store(move |store| delete_area(store.conn_mut(), &circle))
        .await?;
    state.nudge_warmer(Vec::new());
    log_stderr(&format!("trackex-hub: delete area deleted={deleted}"));
    Ok(Json(Deleted { deleted }))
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
    let Json(c) =
        Json::<Circle>::from_bytes(bytes).map_err(|e| ApiError::invalid_body(e.body_text()))?;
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

/// What the scan decided; written after the scan finishes.
#[derive(Default)]
struct Plan {
    deleted: Vec<(i64, String, i64, String)>,
    set_break: Vec<i64>,
    set_keep: Vec<i64>,
    days: BTreeSet<String>,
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
    let plan = scan(&tx, target)?;
    {
        let mut key = tx.prepare(
            "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES (?1, ?2, ?3)
             ON CONFLICT DO NOTHING",
        )?;
        let mut del = tx.prepare("DELETE FROM points WHERE id = ?1")?;
        for (id, device_id, ts_ms, source) in &plan.deleted {
            key.execute(params![device_id, ts_ms, source])?;
            del.execute(params![id])?;
        }
        let mut brk = tx.prepare("UPDATE points SET break_before = 1 WHERE id = ?1")?;
        for id in &plan.set_break {
            brk.execute(params![id])?;
        }
        let mut keep = tx.prepare("UPDATE points SET keep = 1 WHERE id = ?1")?;
        for id in &plan.set_keep {
            keep.execute(params![id])?;
        }
    }
    for day in &plan.days {
        rebuild_day(&tx, day)?;
        tiles::retake_bounds(&tx, day)?;
    }
    // A day none of whose rows changed can still hold remaining points of a source on both sides
    // of a new tombstone (mixed UTC offsets near midnight); it is drawn split now, so its geometry
    // and summary are rebuilt too.
    let mut keys: BTreeMap<&str, Vec<i64>> = BTreeMap::new();
    for (_, _, ts_ms, source) in &plan.deleted {
        keys.entry(source.as_str()).or_default().push(*ts_ms);
    }
    for (source, mut ts) in keys {
        ts.sort_unstable();
        for day in geometry::days_spanning(&tx, source, &ts)?.difference(&plan.days) {
            rebuild_day(&tx, day)?;
            geometry::bump_generation(&tx, day)?;
        }
    }
    tx.commit()?;
    Ok(plan.deleted.len())
}

/// One pass over every point in source-sequence order, mirroring `reference.delete_area`.
fn scan(conn: &Connection, target: Target<'_>) -> Result<Plan, StoreError> {
    let mut stmt = conn.prepare(
        "SELECT id, device_id, ts_ms, source, day, lat, lon, break_before, keep FROM points
         ORDER BY source, ts_ms, device_id",
    )?;
    let mut rows = stmt.query([])?;
    let mut plan = Plan::default();
    let mut source: Option<String> = None;
    let mut pending: Option<Pending> = None;
    let mut removed_before = false;
    while let Some(r) = rows.next()? {
        let row = Row {
            id: r.get(0)?,
            device_id: r.get(1)?,
            ts_ms: r.get(2)?,
            source: r.get(3)?,
            day: r.get(4)?,
            lat: r.get(5)?,
            lon: r.get(6)?,
            break_before: r.get(7)?,
            keep: r.get(8)?,
        };
        if source.as_deref() != Some(row.source.as_str()) {
            plan.finish(pending.take());
            removed_before = false;
            source = Some(row.source.clone());
        }
        let here = (row.lat, row.lon);
        let removed = match target {
            Target::Day(day) => row.day == day,
            Target::Area(c) => c.edge_gap(here, here) < 0.0,
        };
        if removed {
            plan.days.insert(row.day);
            plan.deleted
                .push((row.id, row.device_id, row.ts_ms, row.source));
            removed_before = true;
            continue;
        }
        let mut brk = removed_before;
        let mut near = false;
        if let Target::Area(c) = target {
            near = c.edge_gap(here, here) <= KEEP_MARGIN_M;
            if let Some(prev) = pending.as_mut() {
                let gap = c.edge_gap((prev.lat, prev.lon), here);
                brk |= gap < 0.0;
                if gap <= KEEP_MARGIN_M {
                    near = true;
                    prev.near = true;
                }
            }
        }
        plan.finish(pending.take());
        if brk && !row.break_before {
            plan.set_break.push(row.id);
            plan.days.insert(row.day.clone());
        }
        removed_before = false;
        pending = Some(Pending {
            id: row.id,
            day: row.day,
            lat: row.lat,
            lon: row.lon,
            keep: row.keep,
            near,
        });
    }
    plan.finish(pending);
    Ok(plan)
}

#[cfg(test)]
mod tests {
    use super::*;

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
