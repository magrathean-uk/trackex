//! Point rows (interface 1) keyed by the interface 2 idempotency key.

use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};

use super::StoreError;

const MS_PER_DAY: i64 = 86_400_000;

/// The `device_id` every imported point (`health`, `gpx`, `timeline`) is stored and keyed under,
/// whatever install sent it (DEC-054), so a re-import after a reinstall gives the same keys.
pub const IMPORT_DEVICE_ID: &str = "import";

/// Origin of a point.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Source {
    Phone,
    Watch,
    Health,
    Gpx,
    Timeline,
    Overland,
}

impl Source {
    /// The wire and storage name.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Phone => "phone",
            Self::Watch => "watch",
            Self::Health => "health",
            Self::Gpx => "gpx",
            Self::Timeline => "timeline",
            Self::Overland => "overland",
        }
    }

    /// Whether points of this source are imports, keyed under [`IMPORT_DEVICE_ID`].
    pub fn is_import(self) -> bool {
        matches!(self, Self::Health | Self::Gpx | Self::Timeline)
    }
}

/// Stop marker.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Event {
    Arrived,
    Left,
}

impl Event {
    /// The wire and storage name.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Arrived => "arrived",
            Self::Left => "left",
        }
    }
}

/// One point as stored; `device_id`, `ts_ms` and `source` form the idempotency key.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct NewPoint {
    pub device_id: String,
    pub ts_ms: i64,
    pub utc_offset_min: i32,
    pub lat: f64,
    pub lon: f64,
    pub altitude: Option<f64>,
    pub horizontal_accuracy: f64,
    pub speed: f64,
    pub course: f64,
    pub source: Source,
    pub event: Option<Event>,
    pub synthetic: bool,
    pub break_before: bool,
    pub keep: bool,
    /// The import run that wrote the row (imports only), the token delete-keys must match.
    pub import_run: Option<String>,
}

/// Whether `s` is an import run token: 1 to 64 ASCII letters, digits or hyphens.
pub fn is_run_token(s: &str) -> bool {
    (1..=64).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

/// The local calendar date `YYYY-MM-DD` of `ts_ms + utc_offset_min`.
pub fn day_key(ts_ms: i64, utc_offset_min: i32) -> String {
    let local_ms = ts_ms + i64::from(utc_offset_min) * 60_000;
    let (y, m, d) = civil_from_days(local_ms.div_euclid(MS_PER_DAY));
    format!("{y:04}-{m:02}-{d:02}")
}

/// Proleptic Gregorian date of a day count from 1970-01-01 (Howard Hinnant's algorithm).
fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    let y = yoe + era * 400 + i64::from(m <= 2);
    (y, m, d)
}

/// Inserts a point unless its idempotency key is already stored (the first write wins and
/// nothing is updated; see [`set_break`]). Returns whether a row was added.
pub fn insert_point(conn: &Connection, p: &NewPoint) -> Result<bool, StoreError> {
    Ok(insert_point_day(conn, p)?.is_some())
}

/// As [`insert_point`]; returns the `day` of the row it added, `None` when the key was stored already.
/// A stored row may have another day than `p`.
pub(crate) fn insert_point_day(
    conn: &Connection,
    p: &NewPoint,
) -> Result<Option<String>, StoreError> {
    let day = day_key(p.ts_ms, p.utc_offset_min);
    // Cached: a batch inserts up to a thousand points under the store lock, one statement.
    let added = conn
        .prepare_cached(
            "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon, altitude,
                 horizontal_accuracy, speed, course, source, event, synthetic, break_before, keep,
                 import_run)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16)
             ON CONFLICT (device_id, ts_ms, source) DO NOTHING",
        )?
        .execute(params![
            p.device_id,
            p.ts_ms,
            p.utc_offset_min,
            day,
            p.lat,
            p.lon,
            p.altitude,
            p.horizontal_accuracy,
            p.speed,
            p.course,
            p.source.as_str(),
            p.event.map(Event::as_str),
            p.synthetic,
            p.break_before,
            p.keep,
            p.import_run,
        ])?;
    Ok((added == 1).then_some(day))
}

/// What [`set_break`] found in the row it changed; the duplicate that brought the break may carry others.
#[derive(Debug, PartialEq, Eq)]
pub struct BreakSet {
    /// The key the row's cached geometry lives under.
    pub day: String,
    pub keep: bool,
}

/// Sets `break_before` on the stored point with this key, so a duplicate carrying a break never
/// leaves a line across a deleted area. Returns the stored row's values when the flag changed, else `None`.
pub fn set_break(
    conn: &Connection,
    device_id: &str,
    ts_ms: i64,
    source: Source,
) -> Result<Option<BreakSet>, StoreError> {
    Ok(conn
        .prepare_cached(
            "UPDATE points SET break_before = 1
             WHERE device_id = ?1 AND ts_ms = ?2 AND source = ?3 AND break_before = 0
             RETURNING day, keep",
        )?
        .query_row(params![device_id, ts_ms, source.as_str()], |row| {
            Ok(BreakSet {
                day: row.get(0)?,
                keep: row.get(1)?,
            })
        })
        .optional()?)
}

/// Number of stored points.
pub fn count(conn: &Connection) -> Result<i64, StoreError> {
    Ok(conn.query_row("SELECT count(*) FROM points", [], |row| row.get(0))?)
}
