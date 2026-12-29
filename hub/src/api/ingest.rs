//! `POST /v1/ingest/overland` (interface 2): validates a whole Overland batch, then stores its
//! points in one transaction, skipping keys already stored or deleted (interface 5).

use std::collections::{BTreeSet, HashSet};
use std::fmt;

use axum::Json;
use axum::body::Body;
use axum::extract::{Extension, State};
use axum::http::{HeaderMap, StatusCode, Uri};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::de::{self, Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::{Deserialize, Serialize};

use crate::api::{ApiError, ApiState, device_prefix, log_stderr, recovery_gate};
use crate::auth::Device;
use crate::civil::{days_from_civil, days_in_month};
use crate::store::points::{self, Event, NewPoint, Source};
use crate::store::{StoreError, auth as store_auth, geometry};

/// Largest request body (`payload_too_large` above it).
pub const BODY_LIMIT: usize = 4 * 1024 * 1024;

/// Most features in one batch (`too_many_features` above it).
pub const MAX_FEATURES: usize = 1000;

/// Longest accepted `device_id`.
pub const MAX_DEVICE_ID_LEN: usize = 128;

/// This route proves that the Hub understood the coordinate-free gaps before accepting the batch.
pub const WATCH_GAPS_PATH: &str = "/v1/ingest/watch-gaps";

/// The only success reply.
#[derive(Serialize)]
pub struct IngestOk {
    result: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    receipt_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    applied_revision: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    received: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    added: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    dropped_deleted: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    breaks: Option<usize>,
}

/// The handler: all or nothing, then `{"result":"ok"}`.
pub async fn overland(
    State(state): State<ApiState>,
    axum::Extension(device): axum::Extension<Device>,
    admission: Option<Extension<std::sync::Arc<recovery_gate::ManagedAdmission>>>,
    uri: Uri,
    headers: HeaderMap,
    body: Body,
) -> Result<Json<IngestOk>, ApiError> {
    let bytes = axum::body::to_bytes(body, BODY_LIMIT).await.map_err(|e| {
        if crate::api::exceeded_limit(&e) {
            ApiError::new(
                StatusCode::PAYLOAD_TOO_LARGE,
                "payload_too_large",
                format!("body above {BODY_LIMIT} bytes"),
            )
        } else {
            // A dropped connection or a malformed chunk is not a size refusal, and the phone
            // should retry it rather than treat the batch as permanently too large.
            ApiError::invalid_body("the request body could not be read")
        }
    })?;
    let (batch, gaps) = parse_batch_for_route(&bytes, uri.path() == WATCH_GAPS_PATH)?;
    let received = batch.len();
    let (counts, receipt_fields) = if let Some(Extension(admission)) = admission {
        let operation_id = recovery_gate::operation_id(&headers).ok_or_else(|| {
            ApiError::new(
                StatusCode::SERVICE_UNAVAILABLE,
                "history_unavailable",
                "a stable operation ID is required for this mutation",
            )
        })?;
        let deltas = admission.deltas().to_path_buf();
        let submitter = device.device_id.clone();
        let receipt = state
            .with_recovery_store(admission, move |store, witness, head| {
                let receipt = witness
                    .accept_input_with_gaps(
                        store.conn_mut(),
                        &deltas,
                        &operation_id,
                        &batch,
                        &gaps,
                        Some(&submitter),
                    )
                    .map_err(ApiError::recovery)?;
                *head = witness.read(store.conn_mut()).map_err(ApiError::recovery)?;
                Ok(receipt)
            })
            .await?;
        (
            BatchCounts {
                added: receipt.added,
                dropped_deleted: receipt.dropped_deleted,
            },
            Some((
                receipt.operation_id,
                receipt.revision,
                receipt.received,
                receipt.added,
                receipt.dropped_deleted,
                receipt.breaks,
            )),
        )
    } else {
        let hash = device.bearer_hash();
        let clock = state.clock();
        let counts = state
            .with_store(move |store| {
                // The grant is checked again under the writer lock, as for deletions: it may have
                // been revoked while the body arrived.
                let tx = store
                    .conn_mut()
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                if !store_auth::recognises(&tx, &hash, &*clock)? {
                    return Ok(None);
                }
                let counts = apply_batch(&tx, &batch, &gaps, None)?;
                tx.commit()?;
                Ok(Some(counts))
            })
            .await?
            .ok_or_else(ApiError::unauthorized)?;
        (counts, None)
    };
    state.nudge_warmer(Vec::new());
    log_stderr(&format!(
        "trackex-hub: {}",
        ingest_line(&device_prefix(&device.device_id), received, counts)
    ));
    let receipt_fields = receipt_fields.map(
        |(receipt_id, revision, received, added, dropped_deleted, breaks)| {
            (
                Some(receipt_id),
                Some(revision),
                Some(received),
                Some(added),
                Some(dropped_deleted),
                Some(breaks),
            )
        },
    );
    let (receipt_id, applied_revision, received, added, dropped_deleted, breaks) =
        receipt_fields.unwrap_or((None, None, None, None, None, None));
    Ok(Json(IngestOk {
        result: "ok",
        receipt_id,
        applied_revision,
        received,
        added,
        dropped_deleted,
        breaks,
    }))
}

/// Parses and validates a request body into points in batch order. Any failure rejects the
/// whole batch: 400 `too_many_features` above [`MAX_FEATURES`], otherwise 400 `invalid_body`.
pub fn parse_batch(bytes: &[u8]) -> Result<Vec<NewPoint>, ApiError> {
    parse_batch_for_route(bytes, false).map(|(points, _)| points)
}

fn parse_batch_for_route(
    bytes: &[u8],
    accepts_gaps: bool,
) -> Result<(Vec<NewPoint>, Vec<WatchPrivacyGap>), ApiError> {
    // Pass 1: well-formed JSON without duplicate member names at any depth.
    let Json(NoDuplicates) = Json::<NoDuplicates>::from_bytes(bytes)
        .map_err(|e| ApiError::invalid_body(e.body_text()))?;
    // Pass 2: the feature count, before any feature is looked at.
    let shape = Json::<Object<Shape>>::from_bytes(bytes)
        .map_err(|e| ApiError::invalid_body(e.body_text()))?;
    match shape.0.0.locations {
        None => return Err(ApiError::invalid_body("missing locations")),
        Some(list) if list.is_empty() => return Err(ApiError::invalid_body("empty locations")),
        Some(list) if list.len() > MAX_FEATURES => {
            return Err(ApiError::new(
                StatusCode::BAD_REQUEST,
                "too_many_features",
                format!("{} features; at most {MAX_FEATURES}", list.len()),
            ));
        }
        Some(_) => {}
    }
    // Pass 3: types, then the value rules.
    let batch = Json::<Object<Batch>>::from_bytes(bytes)
        .map_err(|e| ApiError::invalid_body(e.body_text()))?;
    let Batch {
        locations,
        watch_privacy_gaps,
    } = batch.0.0;
    let watch_privacy_gaps: Vec<WatchPrivacyGap> =
        watch_privacy_gaps.into_iter().map(|gap| gap.0).collect();
    let locations = locations
        .into_iter()
        .enumerate()
        .map(|(i, f)| {
            feature_point(f.0).map_err(|m| ApiError::invalid_body(format!("locations[{i}]: {m}")))
        })
        .collect::<Result<Vec<_>, _>>()?;
    if accepts_gaps == watch_privacy_gaps.is_empty() || watch_privacy_gaps.len() > MAX_FEATURES {
        return Err(ApiError::invalid_body(
            "wrong route or count for Watch privacy gaps",
        ));
    }
    let mut seen = HashSet::new();
    for gap in &watch_privacy_gaps {
        if !points::is_run_token(&gap.device_id)
            || !seen.insert((&gap.device_id, gap.after_ms))
            || !locations.iter().any(|point| {
                point.source == Source::Watch
                    && point.device_id == gap.device_id
                    && point.ts_ms > gap.after_ms
            })
        {
            return Err(ApiError::invalid_body(
                "Watch privacy gap requires a later point owned by the same Watch install",
            ));
        }
    }
    Ok((locations, watch_privacy_gaps))
}

/// Whether the idempotency key belongs to a deleted point (interface 5).
pub fn is_deleted(
    conn: &Connection,
    device_id: &str,
    ts_ms: i64,
    source: Source,
) -> Result<bool, StoreError> {
    Ok(conn
        .prepare_cached(
            "SELECT 1 FROM deleted_keys WHERE device_id = ?1 AND ts_ms = ?2 AND source = ?3",
        )?
        .query_row(params![device_id, ts_ms, source.as_str()], |_| Ok(()))
        .optional()?
        .is_some())
}

/// Stores a validated batch in one transaction: a point whose key is deleted is dropped, one
/// whose key is stored (earlier or in this batch) is ignored, except that its `break_before`
/// sets the stored point's. The cached geometry of every day that gained a point or a break is
/// cleared so it is rebuilt. Returns the number of points added.
pub fn store_batch(conn: &mut Connection, batch: &[NewPoint]) -> Result<usize, StoreError> {
    store_batch_counts(conn, batch).map(|c| c.added)
}

/// What [`store_batch_counts`] did with a batch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BatchCounts {
    /// Points stored.
    pub added: usize,
    /// Points dropped because their key was deleted (interface 5).
    pub dropped_deleted: usize,
}

/// The ingest log line (no coordinates): how many points arrived, were stored, were dropped as
/// deleted and were ignored as duplicates.
fn ingest_line(device: &str, received: usize, counts: BatchCounts) -> String {
    let duplicate = received.saturating_sub(counts.added + counts.dropped_deleted);
    format!(
        "ingest device={device} received={received} added={} dropped_deleted={} duplicate={duplicate}",
        counts.added, counts.dropped_deleted
    )
}

/// [`store_batch`] that also reports how many points were dropped as deleted.
pub fn store_batch_counts(
    conn: &mut Connection,
    batch: &[NewPoint],
) -> Result<BatchCounts, StoreError> {
    let tx = conn.transaction()?;
    let counts = apply_batch(&tx, batch, &[], None)?;
    tx.commit()?;
    Ok(counts)
}

/// Apply a batch inside the caller's transaction and capture its exact durable effects.
pub(crate) fn store_batch_tx(
    conn: &Connection,
    batch: &[NewPoint],
    gaps: &[WatchPrivacyGap],
) -> Result<(BatchCounts, InputDelta), StoreError> {
    let mut delta = InputDelta {
        points: Vec::new(),
        flags: Vec::new(),
        watch_privacy_gaps: Vec::new(),
    };
    let counts = apply_batch(conn, batch, gaps, Some(&mut delta))?;
    Ok((counts, delta))
}

/// The shared body of every ingest, inside the caller's transaction. It records the durable
/// effects, in the order applied, only when `delta` is given: managed recovery needs them.
fn apply_batch(
    conn: &Connection,
    batch: &[NewPoint],
    gaps: &[WatchPrivacyGap],
    mut delta: Option<&mut InputDelta>,
) -> Result<BatchCounts, StoreError> {
    let mut days = BTreeSet::new();
    // Watch points, as (day, install, time), whose derived break this batch changes.
    let mut flipped = BTreeSet::new();
    let mut added = 0;
    let mut dropped_deleted = 0;
    for p in batch {
        if is_deleted(conn, &p.device_id, p.ts_ms, p.source)? {
            dropped_deleted += 1;
            continue;
        }
        if let Some(day) = points::insert_point_day(conn, p)? {
            added += 1;
            if let Some(delta) = delta.as_deref_mut() {
                delta.points.push(p.clone());
            }
            days.insert(day);
            if p.source == Source::Watch
                && let Some((day, ts_ms)) = watch_gap_successor_flip(conn, &p.device_id, p.ts_ms)?
            {
                flipped.insert((day, p.device_id.clone(), ts_ms));
            }
        } else if p.break_before
            && let Some(stored) = points::set_break(conn, &p.device_id, p.ts_ms, p.source)?
        {
            if let Some(delta) = delta.as_deref_mut() {
                delta.flags.push(crate::recovery::UndoFlag {
                    device_id: p.device_id.clone(),
                    ts_ms: p.ts_ms,
                    source: p.source.as_str().into(),
                    old_break: false,
                    old_keep: stored.keep,
                    new_break: true,
                    new_keep: stored.keep,
                });
            }
            days.insert(stored.day);
        }
    }
    for gap in gaps {
        if conn.execute(
            "INSERT INTO watch_privacy_gap (device_id, t_ms) VALUES (?1, ?2) ON CONFLICT DO NOTHING",
            params![gap.device_id, gap.after_ms],
        )? != 0 {
            if let Some(delta) = delta.as_deref_mut() {
                delta.watch_privacy_gaps.push(gap.clone());
            }
            for (day, ts_ms) in geometry::watch_gap_flips(conn, &gap.device_id, gap.after_ms)? {
                let point = (day, gap.device_id.clone(), ts_ms);
                // A new point of this batch took the break away and the gap gives it back.
                if !flipped.remove(&point) {
                    flipped.insert(point);
                }
            }
        }
    }
    let flipped_days: BTreeSet<String> = flipped.into_iter().map(|(day, ..)| day).collect();
    for day in flipped_days {
        geometry::bump_generation(conn, &day)?;
        days.insert(day);
    }
    for day in &days {
        geometry::clear_day(conn, day)?;
    }
    Ok(BatchCounts {
        added,
        dropped_deleted,
    })
}

/// Call after the Watch point of `device` at `at` was inserted or removed. Adds the day of the
/// install's next Watch point when that point's derived break changed. No other point of another
/// local day can be affected; the day of the changed point is the caller's to clear.
///
/// The next point changes only when a gap lies from the point before `at` up to `at` (so the
/// point at `at` takes over, or hands back, the first place after it), no gap lies from `at` up
/// to the next point, and nothing else breaks it: neither its stored flag nor an earlier point
/// of the install on its own day, which lies before that gap and so keeps the day's edge broken.
pub(crate) fn watch_gap_successor_changed(
    conn: &Connection,
    device: &str,
    at: i64,
    days: &mut BTreeSet<String>,
) -> Result<(), StoreError> {
    days.extend(watch_gap_successor_flip(conn, device, at)?.map(|(day, _)| day));
    Ok(())
}

/// The day and time of that next point, when its derived break changed.
fn watch_gap_successor_flip(
    conn: &Connection,
    device: &str,
    at: i64,
) -> Result<Option<(String, i64)>, StoreError> {
    Ok(conn
        .prepare_cached(
            "SELECT succ.day, succ.ts_ms FROM (
                 SELECT day, ts_ms, break_before FROM points
                 WHERE device_id=?1 AND source='watch' AND ts_ms>?2 ORDER BY ts_ms LIMIT 1
             ) AS succ
             WHERE NOT succ.break_before
               AND EXISTS (
                   SELECT 1 FROM watch_privacy_gap AS gap
                   WHERE gap.device_id=?1 AND gap.t_ms<?2 AND gap.t_ms >= coalesce((
                       SELECT ts_ms FROM points
                       WHERE device_id=?1 AND source='watch' AND ts_ms<?2
                       ORDER BY ts_ms DESC LIMIT 1
                   ), -9223372036854775808)
               )
               AND NOT EXISTS (
                   SELECT 1 FROM watch_privacy_gap
                   WHERE device_id=?1 AND t_ms>=?2 AND t_ms<succ.ts_ms
               )
               AND NOT EXISTS (
                   SELECT 1 FROM points AS prev
                   WHERE prev.day=succ.day AND prev.ts_ms<succ.ts_ms
                     AND prev.ts_ms>succ.ts_ms-187200000
                     AND prev.device_id=?1 AND prev.source='watch'
               )",
        )?
        .query_row(params![device, at], |row| Ok((row.get(0)?, row.get(1)?)))
        .optional()?)
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct InputDelta {
    pub points: Vec<NewPoint>,
    pub flags: Vec<crate::recovery::UndoFlag>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub watch_privacy_gaps: Vec<WatchPrivacyGap>,
}

/// A coordinate-free boundary on one known Watch install's stream.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WatchPrivacyGap {
    pub device_id: String,
    pub after_ms: i64,
}

#[derive(Deserialize)]
struct Shape {
    locations: Option<Vec<IgnoredAny>>,
}

#[derive(Deserialize)]
struct Batch {
    locations: Vec<Object<Feature>>,
    #[serde(default)]
    watch_privacy_gaps: Vec<Object<WatchPrivacyGap>>,
}

/// A value that must be a JSON object. Serde's derived struct visitors also take a JSON array
/// and fill the fields by position; the request schemas allow objects only.
struct Object<T>(T);

impl<'de, T: Deserialize<'de>> Deserialize<'de> for Object<T> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        struct ObjectVisitor<T>(std::marker::PhantomData<T>);

        impl<'de, T: Deserialize<'de>> Visitor<'de> for ObjectVisitor<T> {
            type Value = Object<T>;

            fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
                f.write_str("a JSON object")
            }

            fn visit_map<A: MapAccess<'de>>(self, map: A) -> Result<Object<T>, A::Error> {
                T::deserialize(de::value::MapAccessDeserializer::new(map)).map(Object)
            }
        }

        d.deserialize_map(ObjectVisitor(std::marker::PhantomData))
    }
}

#[derive(Deserialize)]
struct Feature {
    #[serde(rename = "type")]
    kind: String,
    geometry: Object<Geometry>,
    properties: Object<Properties>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Geometry {
    #[serde(rename = "type")]
    kind: String,
    coordinates: Vec<f64>,
}

/// Overland properties; a present member must have its type (null is not a number or flag).
#[derive(Deserialize)]
struct Properties {
    timestamp: String,
    #[serde(default, deserialize_with = "present")]
    speed: Option<f64>,
    #[serde(default, deserialize_with = "present")]
    horizontal_accuracy: Option<f64>,
    #[serde(default, deserialize_with = "present")]
    altitude: Option<f64>,
    #[serde(default, deserialize_with = "present")]
    course: Option<f64>,
    #[serde(default, deserialize_with = "present")]
    device_id: Option<String>,
    #[serde(default, deserialize_with = "present")]
    trackex_source: Option<String>,
    #[serde(default)]
    trackex_event: Option<String>,
    #[serde(default, deserialize_with = "present")]
    trackex_synthetic: Option<bool>,
    #[serde(default, deserialize_with = "present")]
    trackex_break: Option<bool>,
    #[serde(default, deserialize_with = "present")]
    trackex_keep: Option<bool>,
    #[serde(default, deserialize_with = "present")]
    trackex_import_run: Option<String>,
}

fn present<'de, D: Deserializer<'de>, T: Deserialize<'de>>(d: D) -> Result<Option<T>, D::Error> {
    T::deserialize(d).map(Some)
}

/// Negative means unknown and is stored as -1.
fn unknown_as_minus_one(v: Option<f64>) -> f64 {
    match v {
        Some(x) if x >= 0.0 => x,
        _ => -1.0,
    }
}

/// Longest stretch of request text a validation message repeats.
const ECHO_CHARS: usize = 64;

/// `text` as a quoted, escaped literal for a validation message, cut to [`ECHO_CHARS`]
/// characters: the error envelope's message holds at most 1,024.
fn echo(text: &str) -> String {
    let mut chars = text.chars();
    let head: String = chars.by_ref().take(ECHO_CHARS).collect();
    if chars.next().is_none() {
        format!("{head:?}")
    } else {
        format!("{head:?}...")
    }
}

fn feature_point(f: Feature) -> Result<NewPoint, String> {
    let (geometry, p) = (f.geometry.0, f.properties.0);
    if f.kind != "Feature" {
        return Err(format!("type {} is not Feature", echo(&f.kind)));
    }
    if geometry.kind != "Point" {
        return Err(format!(
            "geometry type {} is not Point",
            echo(&geometry.kind)
        ));
    }
    let c = &geometry.coordinates;
    if !(2..=3).contains(&c.len()) {
        return Err(format!("{} coordinates; expected 2 or 3", c.len()));
    }
    let (lon, lat) = (c[0], c[1]);
    if !(-180.0..=180.0).contains(&lon) {
        return Err(format!("longitude {lon} out of range"));
    }
    if !(-90.0..=90.0).contains(&lat) {
        return Err(format!("latitude {lat} out of range"));
    }
    let (ts_ms, utc_offset_min) = parse_timestamp(&p.timestamp)?;
    // Here and not in `parse_timestamp`: a key deletion still takes year 0000, for a point an older
    // hub stored.
    if crate::geo::is_before_first_date(ts_ms, utc_offset_min) {
        return Err(format!(
            "timestamp {} falls before 0001-01-01",
            echo(&p.timestamp)
        ));
    }
    if crate::geo::is_after_last_date(ts_ms, utc_offset_min) {
        return Err(format!(
            "timestamp {} falls after 9999-12-31",
            echo(&p.timestamp)
        ));
    }
    if p.course.is_some_and(|c| c >= 360.0) {
        return Err("course must be below 360".into());
    }
    let sent_device_id = p.device_id.unwrap_or_default();
    if sent_device_id.chars().count() > MAX_DEVICE_ID_LEN {
        return Err(format!("device_id longer than {MAX_DEVICE_ID_LEN}"));
    }
    let source = match p.trackex_source.as_deref() {
        None | Some("overland") => Source::Overland,
        Some("phone") => Source::Phone,
        Some("watch") => Source::Watch,
        Some("health") => Source::Health,
        Some("gpx") => Source::Gpx,
        Some("timeline") => Source::Timeline,
        Some(other) => return Err(format!("unknown trackex_source {}", echo(other))),
    };
    // Imports are keyed under one install-independent id (DEC-054), before the deleted-key check.
    let device_id = if source.is_import() {
        points::IMPORT_DEVICE_ID.to_owned()
    } else {
        sent_device_id
    };
    if let Some(run) = &p.trackex_import_run
        && !points::is_run_token(run)
    {
        return Err("trackex_import_run is not 1 to 64 letters, digits or hyphens".into());
    }
    let import_run = if source.is_import() {
        p.trackex_import_run
    } else {
        None
    };
    let event = match p.trackex_event.as_deref() {
        None => None,
        Some("arrived") => Some(Event::Arrived),
        Some("left") => Some(Event::Left),
        Some(other) => return Err(format!("unknown trackex_event {}", echo(other))),
    };
    Ok(NewPoint {
        device_id,
        ts_ms,
        utc_offset_min,
        lat,
        lon,
        altitude: p.altitude,
        horizontal_accuracy: unknown_as_minus_one(p.horizontal_accuracy),
        speed: unknown_as_minus_one(p.speed),
        course: unknown_as_minus_one(p.course),
        source,
        event,
        synthetic: p.trackex_synthetic.unwrap_or(false),
        break_before: p.trackex_break.unwrap_or(false),
        keep: p.trackex_keep.unwrap_or(false),
        import_run,
    })
}

/// Parses an ISO 8601 date-time with an offset into (UTC milliseconds, offset minutes).
///
/// Accepted: `YYYY-MM-DD` `T` `hh:mm:ss`, an optional fraction (`.` and one or more digits,
/// truncated to milliseconds), then `Z`, `+hh:mm`, `+hhmm` or `+hh` (or `-`). `T` and `Z` may
/// be lower case. The date must exist, hours 00-23, minutes and seconds 00-59, and the offset
/// at most 14:00 either way.
pub fn parse_timestamp(s: &str) -> Result<(i64, i32), String> {
    let bad = || {
        format!(
            "timestamp {} is not an ISO 8601 date-time with an offset",
            echo(s)
        )
    };
    let b = s.as_bytes();
    if b.len() < 20
        || b[4] != b'-'
        || b[7] != b'-'
        || !matches!(b[10], b'T' | b't')
        || b[13] != b':'
        || b[16] != b':'
    {
        return Err(bad());
    }
    let num = |from: usize, to: usize| -> Result<i64, String> {
        let part = &b[from..to];
        if part.iter().all(u8::is_ascii_digit) {
            Ok(part.iter().fold(0, |n, d| n * 10 + i64::from(d - b'0')))
        } else {
            Err(bad())
        }
    };
    let (year, month, day) = (num(0, 4)?, num(5, 7)?, num(8, 10)?);
    let (hour, minute, second) = (num(11, 13)?, num(14, 16)?, num(17, 19)?);
    let mut i = 19;
    let mut millis = 0;
    if b[i] == b'.' {
        let start = i + 1;
        let mut end = start;
        while end < b.len() && b[end].is_ascii_digit() {
            end += 1;
        }
        if end == start {
            return Err(bad());
        }
        let digits = &b[start..end.min(start + 3)];
        millis = digits.iter().fold(0, |n, d| n * 10 + i64::from(d - b'0'))
            * 10_i64.pow(3 - digits.len() as u32);
        i = end;
    }
    let offset_min = match &b[i..] {
        [b'Z' | b'z'] => 0,
        [sign @ (b'+' | b'-'), rest @ ..] => {
            let (h, m) = match rest {
                [_, _] => (num(i + 1, i + 3)?, 0),
                [_, _, _, _] => (num(i + 1, i + 3)?, num(i + 3, i + 5)?),
                [_, _, b':', _, _] => (num(i + 1, i + 3)?, num(i + 4, i + 6)?),
                _ => return Err(bad()),
            };
            if m > 59 || h * 60 + m > 840 {
                return Err(bad());
            }
            let total = i32::try_from(h * 60 + m).map_err(|_| bad())?;
            if *sign == b'-' { -total } else { total }
        }
        _ => return Err(bad()),
    };
    if !(1..=12).contains(&month) || day < 1 || day > days_in_month(year, month) {
        return Err(format!("timestamp {} names an impossible date", echo(s)));
    }
    if hour > 23 || minute > 59 || second > 59 {
        return Err(format!("timestamp {} names an impossible time", echo(s)));
    }
    let local_ms = days_from_civil(year, month, day) * 86_400_000
        + (hour * 3600 + minute * 60 + second) * 1000
        + millis;
    let ts_ms = local_ms - i64::from(offset_min) * 60_000;
    // The instant itself must fall in 0000-01-01Z..=9999-12-31T23:59:59.999Z: a local year 0000
    // or 9999 with an offset can leave it, and the hub could neither echo such an instant as a
    // four-digit year nor name it in a key deletion.
    const MIN_MS: i64 = -62_167_219_200_000;
    const MAX_MS: i64 = 253_402_300_799_999;
    if !(MIN_MS..=MAX_MS).contains(&ts_ms) {
        return Err(format!(
            "timestamp {} falls outside years 0000 to 9999 UTC",
            echo(s)
        ));
    }
    Ok((ts_ms, offset_min))
}

/// Accepts any JSON value and fails on a duplicate member name in any object.
struct NoDuplicates;

impl<'de> Deserialize<'de> for NoDuplicates {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        d.deserialize_any(NoDuplicatesVisitor)
    }
}

struct NoDuplicatesVisitor;

impl<'de> Visitor<'de> for NoDuplicatesVisitor {
    type Value = NoDuplicates;

    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("a JSON value")
    }

    fn visit_bool<E>(self, _: bool) -> Result<NoDuplicates, E> {
        Ok(NoDuplicates)
    }
    fn visit_i64<E>(self, _: i64) -> Result<NoDuplicates, E> {
        Ok(NoDuplicates)
    }
    fn visit_u64<E>(self, _: u64) -> Result<NoDuplicates, E> {
        Ok(NoDuplicates)
    }
    fn visit_f64<E>(self, _: f64) -> Result<NoDuplicates, E> {
        Ok(NoDuplicates)
    }
    fn visit_str<E>(self, _: &str) -> Result<NoDuplicates, E> {
        Ok(NoDuplicates)
    }
    fn visit_unit<E>(self) -> Result<NoDuplicates, E> {
        Ok(NoDuplicates)
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<NoDuplicates, A::Error> {
        while seq.next_element::<NoDuplicates>()?.is_some() {}
        Ok(NoDuplicates)
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<NoDuplicates, A::Error> {
        let mut seen = HashSet::new();
        while let Some(key) = map.next_key::<String>()? {
            if seen.contains(&key) {
                return Err(de::Error::custom(format!("duplicate member name {key:?}")));
            }
            seen.insert(key);
            map.next_value::<NoDuplicates>()?;
        }
        Ok(NoDuplicates)
    }
}

#[cfg(test)]
#[path = "ingest_tests.rs"]
mod capture_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::migrations;

    fn point(ts_ms: i64) -> NewPoint {
        NewPoint {
            device_id: "dev".into(),
            ts_ms,
            utc_offset_min: 0,
            lat: 50.0,
            lon: 10.0,
            altitude: None,
            horizontal_accuracy: 5.0,
            speed: 1.0,
            course: -1.0,
            source: Source::Phone,
            event: None,
            synthetic: false,
            break_before: false,
            keep: false,
            import_run: None,
        }
    }

    #[test]
    fn batch_counts_separate_added_deleted_and_duplicate_points() {
        let mut conn = Connection::open_in_memory().unwrap();
        migrations::migrate(&mut conn).unwrap();
        conn.execute(
            "INSERT INTO deleted_keys (device_id, ts_ms, source) VALUES ('dev', 2000, 'phone')",
            [],
        )
        .unwrap();
        let batch = [point(1000), point(2000), point(3000), point(3000)];
        let counts = store_batch_counts(&mut conn, &batch).unwrap();
        assert_eq!(
            counts,
            BatchCounts {
                added: 2,
                dropped_deleted: 1
            }
        );
        assert_eq!(store_batch(&mut conn, &batch).unwrap(), 0);
        assert_eq!(
            ingest_line("0123abcd", batch.len(), counts),
            "ingest device=0123abcd received=4 added=2 dropped_deleted=1 duplicate=1"
        );
    }

    /// A duplicate may name another offset and keep flag than the row it brings a break to: the day cleared and the
    /// flags recorded for an undo are the stored row's.
    #[test]
    fn a_break_from_a_duplicate_uses_the_stored_points_day_and_keep_flag() {
        let mut conn = Connection::open_in_memory().unwrap();
        migrations::migrate(&mut conn).unwrap();
        // 2026-06-14T23:30:00Z: at offset 0 on the 14th, at +60 on the 15th.
        let late = 1_781_479_800_000;
        let stored = [false, true].map(|keep| NewPoint {
            keep,
            ..point(late + i64::from(keep))
        });
        let (counts, delta) = store_batch_tx(&conn, &stored, &[]).unwrap();
        assert_eq!((counts.added, delta.points.len()), (2, 2));
        assert!(delta.flags.is_empty());

        let days = ["2026-06-13", "2026-06-14", "2026-06-15"];
        let build = |conn: &Connection| {
            for day in days {
                geometry::put(conn, day, 0, "", 0).unwrap();
            }
        };
        let built = |conn: &Connection| days.map(|day| geometry::has(conn, day, 0).unwrap());
        build(&conn);
        // Both copies carry the other keep flag and offset, and a new point comes with them.
        let mut batch: Vec<NewPoint> = stored
            .iter()
            .map(|p| NewPoint {
                utc_offset_min: 60,
                break_before: true,
                keep: !p.keep,
                ..p.clone()
            })
            .collect();
        batch.push(point(late - 86_400_000));
        let tx = conn.transaction().unwrap();
        let (counts, delta) = store_batch_tx(&tx, &batch, &[]).unwrap();
        assert_eq!((counts.added, counts.dropped_deleted), (1, 0));
        let flags: Vec<_> = delta
            .flags
            .iter()
            .map(|f| {
                (
                    f.ts_ms - late,
                    f.old_break,
                    f.new_break,
                    f.old_keep,
                    f.new_keep,
                )
            })
            .collect();
        assert_eq!(
            flags,
            [(0, false, true, false, false), (1, false, true, true, true)]
        );
        assert_eq!(built(&tx), [false, false, true]);
        drop(tx);
        assert_eq!(built(&conn), [true; 3], "rolled back");

        let tx = conn.transaction().unwrap();
        store_batch_tx(&tx, &batch, &[]).unwrap();
        tx.commit().unwrap();
        build(&conn);
        // Delivered again, nothing changes and nothing is cleared.
        let (counts, delta) = store_batch_tx(&conn, &batch, &[]).unwrap();
        assert_eq!((counts.added, delta.points.len()), (0, 0));
        assert!(delta.flags.is_empty());
        assert_eq!(built(&conn), [true; 3]);
    }

    /// A point whose UTC or local date lies before year 1 is refused, and its batch with it; the
    /// first instant of year 1 on both clocks is not.
    #[test]
    fn a_point_dated_before_year_one_is_refused() {
        let body = |ts: &str| {
            format!(
                r#"{{"locations":[{{"type":"Feature","geometry":{{"type":"Point","coordinates":[10,50]}},"properties":{{"timestamp":"{ts}"}}}}]}}"#
            )
        };
        for refused in [
            "0000-06-14T11:00:00Z",
            "0000-12-31T23:59:59.999Z",
            // Year 1 in UTC only, then on the local calendar only.
            "0000-12-31T23:00:00-05:00",
            "0001-01-01T01:00:00+05:00",
        ] {
            let e = parse_batch(body(refused).as_bytes()).expect_err(refused);
            assert_eq!(e.code, "invalid_body", "{refused}");
            assert!(e.message.contains("before 0001-01-01"), "{}", e.message);
        }
        for accepted in [
            "0001-01-01T00:00:00Z",
            "0001-01-01T05:00:00+05:00",
            "0001-01-01T00:00:00-05:00",
        ] {
            assert_eq!(parse_batch(body(accepted).as_bytes()).unwrap().len(), 1);
        }
    }

    /// HUB-08: a late privacy gap drops the built geometry of every day whose derived Watch
    /// breaks it changes, not only the day of its first later Watch point.
    #[test]
    fn late_watch_gap_clears_every_day_it_breaks() {
        let mut conn = Connection::open_in_memory().unwrap();
        migrations::migrate(&mut conn).unwrap();
        // 2026-06-14T22:30:00Z, half an hour before local midnight at +01:00.
        let gap = 1_781_476_200_000;
        let watch = |ts_ms, utc_offset_min| NewPoint {
            source: Source::Watch,
            utc_offset_min,
            ..point(ts_ms)
        };
        let batch = [
            watch(gap - 60_000, 60),
            watch(gap + 30_000, 120),
            watch(gap + 90_000, 60),
        ];
        store_batch(&mut conn, &batch).unwrap();
        for day in ["2026-06-14", "2026-06-15"] {
            geometry::put(&conn, day, 0, "{}", 0).unwrap();
        }
        let gaps = [WatchPrivacyGap {
            device_id: "dev".into(),
            after_ms: gap,
        }];
        let tx = conn.transaction().unwrap();
        store_batch_tx(&tx, &[], &gaps).unwrap();
        tx.commit().unwrap();
        for day in ["2026-06-14", "2026-06-15"] {
            assert!(
                !geometry::has(&conn, day, 0).unwrap(),
                "{day} kept its lines"
            );
        }
    }
}
