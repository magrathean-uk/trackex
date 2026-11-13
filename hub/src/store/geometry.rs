//! Cached simplified geometry per local day and level, and the point queries that build it.

use rusqlite::{Connection, OptionalExtension, Row, params};

use super::StoreError;
use super::points::{Event, NewPoint, Source};

/// Replaces the geometry of `day` at `level`.
pub fn put(
    conn: &Connection,
    day: &str,
    level: u8,
    geojson: &str,
    vertex_count: u32,
) -> Result<(), StoreError> {
    conn.execute(
        "INSERT INTO day_geometry (day, level, geojson, vertex_count) VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT (day, level) DO UPDATE
         SET geojson = excluded.geojson, vertex_count = excluded.vertex_count",
        params![day, level, geojson, vertex_count],
    )?;
    Ok(())
}

/// The geometry of `day` at `level` and its vertex count, if built.
pub fn get(conn: &Connection, day: &str, level: u8) -> Result<Option<(String, u32)>, StoreError> {
    Ok(conn
        .query_row(
            "SELECT geojson, vertex_count FROM day_geometry WHERE day = ?1 AND level = ?2",
            params![day, level],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?)
}

/// Removes every level of `day`; returns the number of rows removed.
pub fn clear_day(conn: &Connection, day: &str) -> Result<usize, StoreError> {
    Ok(conn.execute("DELETE FROM day_geometry WHERE day = ?1", params![day])?)
}

/// The interface 3 rule 2 order: timestamp, source priority, device, then source name.
const POINT_ORDER: &str = "ts_ms, CASE source WHEN 'phone' THEN 0 WHEN 'watch' THEN 1
    WHEN 'health' THEN 2 WHEN 'gpx' THEN 3 WHEN 'timeline' THEN 3 ELSE 4 END, device_id, source";

const POINT_COLUMNS: &str = "device_id, ts_ms, utc_offset_min, lat, lon, altitude,
    horizontal_accuracy, speed, course, source, event, synthetic, break_before, keep";

fn source_of(s: &str) -> Source {
    match s {
        "phone" => Source::Phone,
        "watch" => Source::Watch,
        "health" => Source::Health,
        "gpx" => Source::Gpx,
        "timeline" => Source::Timeline,
        _ => Source::Overland,
    }
}

fn point_from_row(row: &Row<'_>) -> rusqlite::Result<NewPoint> {
    let source: String = row.get(9)?;
    let event: Option<String> = row.get(10)?;
    Ok(NewPoint {
        device_id: row.get(0)?,
        ts_ms: row.get(1)?,
        utc_offset_min: row.get(2)?,
        lat: row.get(3)?,
        lon: row.get(4)?,
        altitude: row.get(5)?,
        horizontal_accuracy: row.get(6)?,
        speed: row.get(7)?,
        course: row.get(8)?,
        source: source_of(&source),
        event: match event.as_deref() {
            Some("arrived") => Some(Event::Arrived),
            Some("left") => Some(Event::Left),
            _ => None,
        },
        synthetic: row.get(11)?,
        break_before: row.get(12)?,
        keep: row.get(13)?,
    })
}

/// Every point of the local day `day`, all sources, in interface 3 rule 2 order.
pub fn day_points(conn: &Connection, day: &str) -> Result<Vec<NewPoint>, StoreError> {
    day_points_page(conn, day, 0, i64::MAX)
}

/// At most `limit` points of `day` after the first `offset`, in interface 3 rule 2 order.
pub fn day_points_page(
    conn: &Connection,
    day: &str,
    offset: i64,
    limit: i64,
) -> Result<Vec<NewPoint>, StoreError> {
    let mut stmt = conn.prepare_cached(&format!(
        "SELECT {POINT_COLUMNS} FROM points WHERE day = ?1 ORDER BY {POINT_ORDER}
         LIMIT ?2 OFFSET ?3"
    ))?;
    let rows = stmt.query_map(params![day, limit, offset], point_from_row)?;
    Ok(rows.collect::<Result<_, _>>()?)
}

/// Up to `limit` distinct days with points in `from..=to` that sort after `after`, ascending.
pub fn days_between(
    conn: &Connection,
    from: &str,
    to: &str,
    after: Option<&str>,
    limit: i64,
) -> Result<Vec<String>, StoreError> {
    let mut stmt = conn.prepare_cached(
        "SELECT DISTINCT day FROM points WHERE day >= ?1 AND day <= ?2 AND day > ?3
         ORDER BY day LIMIT ?4",
    )?;
    let rows = stmt.query_map(params![from, to, after.unwrap_or(""), limit], |r| r.get(0))?;
    Ok(rows.collect::<Result<_, _>>()?)
}

/// The first day with points in `from..=to` after `after`.
pub fn next_day(
    conn: &Connection,
    from: &str,
    to: &str,
    after: Option<&str>,
) -> Result<Option<String>, StoreError> {
    Ok(conn
        .prepare_cached(
            "SELECT day FROM points WHERE day >= ?1 AND day <= ?2 AND day > ?3
             ORDER BY day LIMIT 1",
        )?
        .query_row(params![from, to, after.unwrap_or("")], |r| r.get(0))
        .optional()?)
}

/// Calls `f` with every stored point and its day, ordered by day.
pub fn scan_points(conn: &Connection, mut f: impl FnMut(&str, NewPoint)) -> Result<(), StoreError> {
    let mut stmt = conn.prepare(&format!(
        "SELECT {POINT_COLUMNS}, day FROM points ORDER BY day"
    ))?;
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        let day: String = row.get(14)?;
        f(&day, point_from_row(row)?);
    }
    Ok(())
}

/// A summary of the stored points that changes with every insert or deletion, and with every
/// content change that can move the displayed points (time, offset, position and source).
///
/// `points.id` has no AUTOINCREMENT, so deleting the newest points and inserting new ones can
/// reuse their ids: the count and id sums alone would then stay the same. Integer sums are taken
/// modulo a prime so they cannot overflow.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct PointsFingerprint {
    count: i64,
    max_id: i64,
    id_sum: i64,
    ts_sum: i64,
    offset_sum: i64,
    source_sum: i64,
    lat_total: f64,
    lon_total: f64,
}

/// The [`PointsFingerprint`] of the stored points.
pub fn points_fingerprint(conn: &Connection) -> Result<PointsFingerprint, StoreError> {
    Ok(conn.query_row(
        "SELECT count(*), coalesce(max(id), 0), coalesce(sum(id), 0),
                coalesce(sum(ts_ms % 1000000007), 0), coalesce(sum(utc_offset_min), 0),
                coalesce(sum(unicode(source) * 16 + length(source)), 0),
                total(lat), total(lon)
         FROM points",
        [],
        |r| {
            Ok(PointsFingerprint {
                count: r.get(0)?,
                max_id: r.get(1)?,
                id_sum: r.get(2)?,
                ts_sum: r.get(3)?,
                offset_sum: r.get(4)?,
                source_sum: r.get(5)?,
                lat_total: r.get(6)?,
                lon_total: r.get(7)?,
            })
        },
    )?)
}

/// The vertex count of `day` at `level`, if built.
pub fn vertex_count(conn: &Connection, day: &str, level: u8) -> Result<Option<u32>, StoreError> {
    Ok(conn
        .prepare_cached("SELECT vertex_count FROM day_geometry WHERE day = ?1 AND level = ?2")?
        .query_row(params![day, level], |r| r.get(0))
        .optional()?)
}
