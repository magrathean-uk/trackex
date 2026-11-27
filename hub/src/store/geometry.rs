//! Cached simplified geometry per local day and level, and the point queries that build it.

use std::collections::BTreeSet;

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

/// True when `day` has geometry at `level`; reads no geometry text.
pub fn has(conn: &Connection, day: &str, level: u8) -> Result<bool, StoreError> {
    Ok(conn
        .prepare_cached("SELECT 1 FROM day_geometry WHERE day = ?1 AND level = ?2")?
        .exists(params![day, level])?)
}

/// True when `day` has geometry and line boxes at `level` (what a tile read needs); reads
/// neither the text nor the boxes.
pub fn is_warm(conn: &Connection, day: &str, level: u8) -> Result<bool, StoreError> {
    Ok(conn
        .prepare_cached(
            "SELECT 1 FROM day_geometry g
             JOIN day_line_boxes b ON b.day = g.day AND b.level = g.level
             WHERE g.day = ?1 AND g.level = ?2",
        )?
        .exists(params![day, level])?)
}

/// Replaces the line boxes of `day` at `level` (migration 0007 has the layout).
pub fn put_boxes(conn: &Connection, day: &str, level: u8, boxes: &[u8]) -> Result<(), StoreError> {
    conn.execute(
        "INSERT INTO day_line_boxes (day, level, boxes) VALUES (?1, ?2, ?3)
         ON CONFLICT (day, level) DO UPDATE SET boxes = excluded.boxes",
        params![day, level, boxes],
    )?;
    Ok(())
}

/// The line boxes of `day` at `level`, if kept.
pub fn get_boxes(conn: &Connection, day: &str, level: u8) -> Result<Option<Vec<u8>>, StoreError> {
    Ok(conn
        .prepare_cached("SELECT boxes FROM day_line_boxes WHERE day = ?1 AND level = ?2")?
        .query_row(params![day, level], |row| row.get(0))
        .optional()?)
}

/// Up to `limit` days with points but without built geometry, newest first (by day text), only
/// days before `before` when given: the background warmer's work list.
pub fn cold_days(
    conn: &Connection,
    before: Option<&str>,
    limit: usize,
) -> Result<Vec<String>, StoreError> {
    let mut stmt = conn.prepare_cached(
        "SELECT d.day FROM day_index d
         WHERE d.point_count > 0 AND (?1 IS NULL OR d.day < ?1)
           AND NOT EXISTS (SELECT 1 FROM day_geometry g WHERE g.day = d.day AND g.level = 0)
         ORDER BY d.day DESC LIMIT ?2",
    )?;
    let limit = i64::try_from(limit).unwrap_or(i64::MAX);
    let rows = stmt.query_map(params![before, limit], |r| r.get(0))?;
    Ok(rows.collect::<Result<_, _>>()?)
}

/// Removes every level of `day`; returns the number of rows removed. Every stored tile the day's
/// bounds touch goes with it (and the bounds), so a changed or deleted day leaves no trace in a
/// tile; the tiles rebuild on their next read.
pub fn clear_day(conn: &Connection, day: &str) -> Result<usize, StoreError> {
    super::tiles::forget_day(conn, day)?;
    conn.execute("DELETE FROM day_line_boxes WHERE day = ?1", params![day])?;
    Ok(conn.execute("DELETE FROM day_geometry WHERE day = ?1", params![day])?)
}

/// Raises the generation of `day`, so its stored summary is recomputed although none of its rows
/// changed (a tombstone between two of its points, DEC-060).
pub fn bump_generation(conn: &Connection, day: &str) -> Result<usize, StoreError> {
    Ok(conn.execute(
        "UPDATE day_index SET generation = generation + 1 WHERE day = ?1",
        params![day],
    )?)
}

/// Wider than the UTC span of any local day (24 h plus the widest offset difference, 28 h).
const DAY_SPAN_MS: i64 = 3 * 86_400_000;

/// The local days holding a point of `source` before and a point after one of `keys`
/// (ascending, UTC ms). A tombstone there splits a pair of that day's points when its lines and
/// summary are drawn (DEC-060), although none of its rows changes. With mixed UTC offsets near
/// midnight such a day can lie apart from the points next to the key in UTC order. One
/// index-backed scan of the source per cluster of keys ([`key_windows`]), so widely spaced keys
/// never read the history between them.
pub fn days_spanning(
    conn: &Connection,
    source: &str,
    keys: &[i64],
) -> Result<BTreeSet<String>, StoreError> {
    let mut stmt = conn.prepare_cached(
        "SELECT day, min(ts_ms), max(ts_ms) FROM points
         WHERE source = ?1 AND ts_ms >= ?2 AND ts_ms <= ?3 GROUP BY day",
    )?;
    let mut days = BTreeSet::new();
    for (from, to, cluster) in key_windows(keys) {
        let rows = stmt.query_map(params![source, from, to], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, i64>(2)?,
            ))
        })?;
        for row in rows {
            let (day, min, max) = row?;
            // Every point of a day lies within DAY_SPAN_MS of a key it spans, so the part of the
            // day inside this window decides it.
            let i = cluster.partition_point(|&k| k <= min);
            if cluster.get(i).is_some_and(|&k| k < max) {
                days.insert(day);
            }
        }
    }
    Ok(days)
}

/// Ascending `keys` grouped so that each group's keys lie within two [`DAY_SPAN_MS`] of the
/// next: each group with the UTC range a scan for it reads, widened by [`DAY_SPAN_MS`] each side.
pub fn key_windows(keys: &[i64]) -> Vec<(i64, i64, &[i64])> {
    let mut out = Vec::new();
    let mut start = 0;
    for i in 1..=keys.len() {
        if i == keys.len() || keys[i] - keys[i - 1] > 2 * DAY_SPAN_MS {
            let cluster = &keys[start..i];
            out.push((
                cluster[0].saturating_sub(DAY_SPAN_MS),
                cluster[cluster.len() - 1].saturating_add(DAY_SPAN_MS),
                cluster,
            ));
            start = i;
        }
    }
    out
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
        import_run: None,
    })
}

/// The query of [`day_points_page`]: `?1` day, `?2` limit, `?3` offset.
pub fn day_points_sql() -> String {
    format!(
        "SELECT {POINT_COLUMNS} FROM points WHERE day = ?1 ORDER BY {POINT_ORDER}
         LIMIT ?2 OFFSET ?3"
    )
}

/// Every point of the local day `day`, all sources, in interface 3 rule 2 order.
pub fn day_points(conn: &Connection, day: &str) -> Result<Vec<NewPoint>, StoreError> {
    day_points_page(conn, day, 0, i64::MAX)
}

/// Every point of `day` with its row id, in interface 3 rule 2 order.
pub fn day_points_with_ids(
    conn: &Connection,
    day: &str,
) -> Result<Vec<(i64, NewPoint)>, StoreError> {
    let mut stmt = conn.prepare_cached(&format!(
        "SELECT {POINT_COLUMNS}, id FROM points WHERE day = ?1 ORDER BY {POINT_ORDER}"
    ))?;
    let rows = stmt.query_map(params![day], |r| Ok((r.get(14)?, point_from_row(r)?)))?;
    Ok(rows.collect::<Result<_, _>>()?)
}

/// At most `limit` points of `day` after the first `offset`, in interface 3 rule 2 order.
pub fn day_points_page(
    conn: &Connection,
    day: &str,
    offset: i64,
    limit: i64,
) -> Result<Vec<NewPoint>, StoreError> {
    let mut stmt = conn.prepare_cached(&day_points_sql())?;
    let rows = stmt.query_map(params![day, limit, offset], point_from_row)?;
    Ok(rows.collect::<Result<_, _>>()?)
}

/// The lower end of a day range `from..` read after the cursor position `after`, as a comparison
/// and its operand. One bound only: given `day >= ?` and `day > ?` together, SQLite seeks the
/// index with one of them and tests the other row by row, which turns every cursor step into a
/// scan from the start of the range.
pub fn lower_bound<'a>(from: &'a str, after: Option<&'a str>) -> (&'static str, &'a str) {
    match after {
        Some(a) if a >= from => (">", a),
        _ => (">=", from),
    }
}

/// The query of [`next_day`] with the lower-bound comparison `op` (`>` or `>=`): `?1` lower
/// bound, `?2` to.
pub fn next_day_sql(op: &str) -> String {
    format!(
        "SELECT day FROM day_index WHERE day {op} ?1 AND day <= ?2 AND point_count > 0
         ORDER BY day LIMIT 1"
    )
}

/// The first day with points in `from..=to` after `after`.
pub fn next_day(
    conn: &Connection,
    from: &str,
    to: &str,
    after: Option<&str>,
) -> Result<Option<String>, StoreError> {
    let (op, lower) = lower_bound(from, after);
    Ok(conn
        .prepare_cached(&next_day_sql(op))?
        .query_row(params![lower, to], |r| r.get(0))
        .optional()?)
}

/// One stored `GET /v1/days` entry.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct StoredSummary {
    pub distance_m: f64,
    pub duration_s: i64,
    pub max_speed_mps: Option<f64>,
    pub point_count: i64,
}

/// A day with points, its generation and its stored summary when that is current.
#[derive(Clone, Debug, PartialEq)]
pub struct DayRow {
    pub day: String,
    pub generation: i64,
    pub summary: Option<StoredSummary>,
}

/// The query of [`day_rows`] with the lower-bound comparison `op` (`>` or `>=`): `?1` lower
/// bound, `?2` to, `?3` limit.
pub fn day_rows_sql(op: &str) -> String {
    format!(
        "SELECT d.day, d.generation, s.distance_m, s.duration_s, s.max_speed_mps, s.point_count
         FROM day_index d
         LEFT JOIN day_summary s ON s.day = d.day AND s.generation = d.generation
         WHERE d.day {op} ?1 AND d.day <= ?2 AND d.point_count > 0
         ORDER BY d.day LIMIT ?3"
    )
}

/// Up to `limit` days with points in `from..=to` that sort after `after`, ascending, each with
/// its stored summary when that was computed at the day's current generation.
pub fn day_rows(
    conn: &Connection,
    from: &str,
    to: &str,
    after: Option<&str>,
    limit: i64,
) -> Result<Vec<DayRow>, StoreError> {
    let (op, lower) = lower_bound(from, after);
    let mut stmt = conn.prepare_cached(&day_rows_sql(op))?;
    let rows = stmt.query_map(params![lower, to, limit], |r| {
        let distance_m: Option<f64> = r.get(2)?;
        let duration_s: Option<i64> = r.get(3)?;
        let point_count: Option<i64> = r.get(5)?;
        let summary = match (distance_m, duration_s, point_count) {
            (Some(distance_m), Some(duration_s), Some(point_count)) => Some(StoredSummary {
                distance_m,
                duration_s,
                max_speed_mps: r.get(4)?,
                point_count,
            }),
            _ => None,
        };
        Ok(DayRow {
            day: r.get(0)?,
            generation: r.get(1)?,
            summary,
        })
    })?;
    Ok(rows.collect::<Result<_, _>>()?)
}

/// Stores the summary of `day` computed at `generation`.
pub fn put_summary(
    conn: &Connection,
    day: &str,
    generation: i64,
    s: &StoredSummary,
) -> Result<(), StoreError> {
    conn.prepare_cached(
        "INSERT INTO day_summary
             (day, generation, distance_m, duration_s, max_speed_mps, point_count)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)
         ON CONFLICT (day) DO UPDATE SET generation = excluded.generation,
             distance_m = excluded.distance_m, duration_s = excluded.duration_s,
             max_speed_mps = excluded.max_speed_mps, point_count = excluded.point_count",
    )?
    .execute(params![
        day,
        generation,
        s.distance_m,
        s.duration_s,
        s.max_speed_mps,
        s.point_count
    ])?;
    Ok(())
}

/// Every day that has ever held points: its generation and its current point count.
pub fn day_generations(conn: &Connection) -> Result<Vec<(String, i64, i64)>, StoreError> {
    let mut stmt =
        conn.prepare_cached("SELECT day, generation, point_count FROM day_index ORDER BY day")?;
    let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
    Ok(rows.collect::<Result<_, _>>()?)
}

/// The vertex count of `day` at `level`, if built.
pub fn vertex_count(conn: &Connection, day: &str, level: u8) -> Result<Option<u32>, StoreError> {
    Ok(conn
        .prepare_cached("SELECT vertex_count FROM day_geometry WHERE day = ?1 AND level = ?2")?
        .query_row(params![day, level], |r| r.get(0))
        .optional()?)
}

#[cfg(test)]
mod key_window_tests {
    use super::*;

    /// Issue #116: keys a year apart are scanned as two short windows, not the year between.
    #[test]
    fn delete_keys_distant_keys_scan_separate_windows() {
        let year = 365 * 86_400_000;
        let keys = [0, 1_000, year, year + 5 * 86_400_000];
        let w = key_windows(&keys);
        assert_eq!(
            w,
            [
                (-DAY_SPAN_MS, 1_000 + DAY_SPAN_MS, &keys[..2]),
                (
                    year - DAY_SPAN_MS,
                    year + 5 * 86_400_000 + DAY_SPAN_MS,
                    &keys[2..]
                ),
            ]
        );
        assert!(key_windows(&[]).is_empty());
    }
}
