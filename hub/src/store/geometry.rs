//! Cached simplified geometry per local day and level, and the point queries that build it.

use std::collections::{BTreeMap, BTreeSet};

use rusqlite::{Connection, OptionalExtension, Row, params};

use super::StoreError;
use super::points::{Event, NewPoint, Source};
use crate::geo::SEGMENT_GAP_MS;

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
        .prepare_cached(
            "SELECT geojson, vertex_count FROM day_geometry WHERE day = ?1 AND level = ?2",
        )?
        .query_row(params![day, level], |row| Ok((row.get(0)?, row.get(1)?)))
        .optional()?)
}

pub(crate) const HAS_SQL: &str = "SELECT 1 FROM day_geometry WHERE day = ?1 AND level = ?2";

/// True when `day` has geometry at `level`; reads no geometry text.
pub fn has(conn: &Connection, day: &str, level: u8) -> Result<bool, StoreError> {
    Ok(conn.prepare_cached(HAS_SQL)?.exists(params![day, level])?)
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
    let mut stmt = conn.prepare_cached(&cold_days_sql(before.is_some()))?;
    let limit = i64::try_from(limit).unwrap_or(i64::MAX);
    let day = |r: &Row<'_>| r.get(0);
    let rows = match before {
        Some(before) => stmt.query_map(params![limit, before], day)?,
        None => stmt.query_map(params![limit], day)?,
    };
    Ok(rows.collect::<Result<_, _>>()?)
}

/// The query of [`cold_days`]: `?1` limit and, when `bounded`, `?2` the day to stay below. The
/// bound is a plain comparison, so the key is sought instead of every newer day being read.
pub fn cold_days_sql(bounded: bool) -> String {
    let bound = if bounded { "AND d.day < ?2" } else { "" };
    format!(
        "SELECT d.day FROM day_index d
         WHERE d.point_count > 0 {bound}
           AND NOT EXISTS (SELECT 1 FROM day_geometry g WHERE g.day = d.day AND g.level = 0)
         ORDER BY d.day DESC LIMIT ?1"
    )
}

/// Removes everything derived from the points of `day`: its stored summary and what
/// [`clear_geometry`] removes, whose row count it returns.
pub fn clear_day(conn: &Connection, day: &str) -> Result<usize, StoreError> {
    conn.execute("DELETE FROM day_summary WHERE day = ?1", params![day])?;
    clear_geometry(conn, day)
}

/// Removes every level of `day`; returns the number of rows removed. Every stored tile the day's
/// bounds touch goes with it (and the bounds), so a changed or deleted day leaves no trace in a
/// tile; the tiles rebuild on their next read.
pub fn clear_geometry(conn: &Connection, day: &str) -> Result<usize, StoreError> {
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

/// The local days holding a point of `source` within `SEGMENT_GAP_MS` before and one within it
/// after one of `keys` (ascending, UTC ms). A tombstone there splits a pair of that day's points
/// when its lines and summary are drawn (DEC-060), although none of its rows changes; points
/// further apart are never joined, so nothing else can change. With mixed UTC offsets near
/// midnight such a day can lie apart from the points next to the key in UTC order. One
/// index-backed scan of the source per cluster of keys ([`key_windows`]), so a sparse undo never
/// reads the history between its keys.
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
            // A pair a key splits lies within SEGMENT_GAP_MS of it, inside this window. A day
            // taken without such a pair is only rebuilt for nothing.
            let i = cluster.partition_point(|&k| k <= min);
            if cluster.get(i).is_some_and(|&k| k < max) {
                days.insert(day);
            }
        }
    }
    Ok(days)
}

/// The local days whose derived Watch breaks the privacy gap of `device` at `after_ms` changes:
/// those of [`watch_gap_flips`].
pub fn watch_gap_days(
    conn: &Connection,
    device: &str,
    after_ms: i64,
) -> Result<BTreeSet<String>, StoreError> {
    let flips = watch_gap_flips(conn, device, after_ms)?;
    Ok(flips.into_iter().map(|(day, _)| day).collect())
}

/// The Watch points (day and time) that break only because of the gap of `device` at `after_ms`,
/// whether or not it is stored yet. Each local day has at most one candidate, its first Watch point
/// of the install after the gap: the install's first later point, or one with an earlier point of
/// its day on the other side of the gap. A local day spans at most 52 hours of UTC (offsets run
/// from -14:00 to +14:00), so the latter lies within that of the gap. A candidate that is already
/// broken, by its stored flag or by another gap, does not change.
pub(crate) fn watch_gap_flips(
    conn: &Connection,
    device: &str,
    after_ms: i64,
) -> Result<Vec<(String, i64)>, StoreError> {
    const DAY_SPAN_MS: i64 = 52 * 3_600_000;
    let candidate = |row: &Row<'_>| -> rusqlite::Result<(String, (i64, bool))> {
        Ok((
            row.get::<_, String>(0)?,
            (row.get::<_, i64>(1)?, row.get::<_, bool>(2)?),
        ))
    };
    // By day: the candidate's time and stored flag.
    let mut candidates = BTreeMap::new();
    let successor = conn
        .prepare_cached(
            "SELECT day, ts_ms, break_before FROM points
             WHERE device_id=?1 AND source='watch' AND ts_ms>?2 ORDER BY ts_ms LIMIT 1",
        )?
        .query_row(params![device, after_ms], candidate)
        .optional()?;
    candidates.extend(successor);
    // With `min`, SQLite takes `break_before` from the row that holds the minimum.
    let mut stmt = conn.prepare_cached(
        "SELECT q.day, min(q.ts_ms), q.break_before FROM points AS q
         WHERE q.device_id=?1 AND q.source='watch' AND q.ts_ms>?2 AND q.ts_ms<=?3
           AND EXISTS (
               SELECT 1 FROM points AS p
               WHERE p.day=q.day AND p.ts_ms<=?2 AND p.device_id=q.device_id
                 AND p.source='watch'
           )
         GROUP BY q.day",
    )?;
    let rows = stmt.query_map(
        params![device, after_ms, after_ms.saturating_add(DAY_SPAN_MS)],
        candidate,
    )?;
    for row in rows {
        let (day, first) = row?;
        candidates.entry(day).or_insert(first);
    }
    // Another gap breaks the candidate when it lies at or after the earlier point of its day, or
    // without one the install's previous point, and before the candidate.
    let mut other = conn.prepare_cached(
        "SELECT 1 FROM watch_privacy_gap
         WHERE device_id=?1 AND t_ms<>?2 AND t_ms<?3 AND t_ms>=coalesce(
             (SELECT ts_ms FROM points
              WHERE day=?4 AND ts_ms<?3 AND device_id=?1 AND source='watch'
              ORDER BY ts_ms DESC LIMIT 1),
             (SELECT ts_ms FROM points
              WHERE device_id=?1 AND source='watch' AND ts_ms<?3
              ORDER BY ts_ms DESC LIMIT 1),
             -9223372036854775808
         )",
    )?;
    let mut flips = Vec::new();
    for (day, (ts_ms, stored_break)) in candidates {
        if !stored_break && !other.exists(params![device, after_ms, ts_ms, day])? {
            flips.push((day, ts_ms));
        }
    }
    Ok(flips)
}

/// Ascending `keys` grouped so that each key lies no more than two `SEGMENT_GAP_MS` after the
/// previous one in its group: each group with the UTC range a scan for it reads, widened by
/// `SEGMENT_GAP_MS` each side.
pub fn key_windows(keys: &[i64]) -> Vec<(i64, i64, &[i64])> {
    let mut out = Vec::new();
    let mut start = 0;
    for i in 1..=keys.len() {
        if i == keys.len() || keys[i] - keys[i - 1] > 2 * SEGMENT_GAP_MS {
            let cluster = &keys[start..i];
            out.push((
                cluster[0].saturating_sub(SEGMENT_GAP_MS),
                cluster[cluster.len() - 1].saturating_add(SEGMENT_GAP_MS),
                cluster,
            ));
            start = i;
        }
    }
    out
}

/// The interface 3 rule 2 order: timestamp, source priority ([`crate::geo::rank`]), device, then
/// source name.
const POINT_ORDER: &str = "ts_ms, CASE source WHEN 'phone' THEN 0 WHEN 'watch' THEN 1
    WHEN 'health' THEN 2 WHEN 'gpx' THEN 3 WHEN 'timeline' THEN 3 ELSE 4 END, device_id, source";

/// The place of one point in [`POINT_ORDER`] within its day, from which a later page goes on.
#[derive(Clone, Debug, PartialEq)]
pub struct PointKey {
    ts_ms: i64,
    source: Source,
    device_id: String,
}

impl PointKey {
    pub fn of(p: &NewPoint) -> Self {
        Self {
            ts_ms: p.ts_ms,
            source: p.source,
            device_id: p.device_id.clone(),
        }
    }

    /// The key as text, `<ts_ms>:<source>:<device>`; [`PointKey::parse`] reads it back.
    pub fn to_text(&self) -> String {
        format!("{}:{}:{}", self.ts_ms, self.source.as_str(), self.device_id)
    }

    pub fn parse(text: &str) -> Option<Self> {
        let mut parts = text.splitn(3, ':');
        let ts_ms = parts.next()?.parse().ok()?;
        let name = parts.next()?;
        let source = source_of(name);
        Some(Self {
            ts_ms,
            source: (source.as_str() == name).then_some(source)?,
            device_id: parts.next()?.to_owned(),
        })
    }
}

/// A Watch point breaks before itself when it is the first later point of its install after a
/// privacy gap, or when a gap of its install lies between it and the install's previous point of
/// the same local day: with mixed UTC offsets the first successor can belong to another day, and
/// the day's own edge must still not cross the gap (HUB-08). Only gaps within 52 hours (the
/// longest UTC span of a local day) can lie after a same-day predecessor, so a point with no gap
/// that close costs one primary key seek.
const POINT_COLUMNS: &str = "device_id, ts_ms, utc_offset_min, lat, lon, altitude,
    horizontal_accuracy, speed, course, source, event, synthetic,
    (break_before OR (source = 'watch' AND (id IN (
        SELECT point_id FROM watch_gap_successor WHERE point_id IS NOT NULL
    ) OR EXISTS (
        SELECT 1 FROM watch_privacy_gap AS gap
        WHERE gap.device_id = points.device_id AND gap.t_ms < points.ts_ms
          AND gap.t_ms > points.ts_ms - 187200000
          AND NOT EXISTS (
              SELECT 1 FROM points AS mid
              WHERE mid.day = points.day AND mid.ts_ms > gap.t_ms AND mid.ts_ms < points.ts_ms
                AND mid.device_id = points.device_id AND mid.source = 'watch'
          )
          AND EXISTS (
              SELECT 1 FROM points AS prev
              WHERE prev.day = points.day AND prev.ts_ms <= gap.t_ms
                AND prev.ts_ms > points.ts_ms - 187200000
                AND prev.device_id = points.device_id AND prev.source = 'watch'
          )
    )))), keep";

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

/// The query of [`day_points_with_ids`]: `?1` day. The columns of [`POINT_COLUMNS`] with the
/// stored break flag, then the row id; the Watch privacy gaps are not read.
pub fn day_points_with_ids_sql() -> String {
    format!(
        "SELECT device_id, ts_ms, utc_offset_min, lat, lon, altitude, horizontal_accuracy,
             speed, course, source, event, synthetic, break_before, keep, id
         FROM points WHERE day = ?1 ORDER BY {POINT_ORDER}"
    )
}

/// Every point of `day` with its row id, in interface 3 rule 2 order, for a deletion.
/// `break_before` is the stored flag only, never a derived Watch break: a later Watch fix can
/// move that one away.
pub fn day_points_with_ids(
    conn: &Connection,
    day: &str,
) -> Result<Vec<(i64, NewPoint)>, StoreError> {
    let mut stmt = conn.prepare_cached(&day_points_with_ids_sql())?;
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

/// The query of [`day_points_after`]: `?1` day, `?2` to `?5` timestamp, source rank, device and
/// source of the point before the page, `?6` limit. The timestamp is given on its own too, so the
/// index on day and time starts at the page instead of at the start of the day.
pub fn day_points_after_sql() -> String {
    format!(
        "SELECT {POINT_COLUMNS} FROM points
         WHERE day = ?1 AND ts_ms >= ?2 AND ({POINT_ORDER}) > (?2, ?3, ?4, ?5)
         ORDER BY {POINT_ORDER} LIMIT ?6"
    )
}

/// At most `limit` points of `day` after the point at `after`, in interface 3 rule 2 order. The
/// points before it are not read, so a page costs the same wherever in the day it lies.
pub fn day_points_after(
    conn: &Connection,
    day: &str,
    after: &PointKey,
    limit: i64,
) -> Result<Vec<NewPoint>, StoreError> {
    let mut stmt = conn.prepare_cached(&day_points_after_sql())?;
    let rows = stmt.query_map(
        params![
            day,
            after.ts_ms,
            crate::geo::rank(after.source),
            after.device_id,
            after.source.as_str(),
            limit
        ],
        point_from_row,
    )?;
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

/// The query of a `GET /v1/tracks` walk with the lower-bound comparison `op` (`>` or `>=`): `?1`
/// lower bound, `?2` to, `?3` level. Each day with points in turn: the day, its point count and
/// the vertex count of its geometry at the level, null when that is not built. It is read a row at
/// a time and has no limit, so the walk stops it where the page ends.
pub fn track_days_sql(op: &str) -> String {
    format!(
        "SELECT d.day, d.point_count, g.vertex_count FROM day_index d
         LEFT JOIN day_geometry g ON g.day = d.day AND g.level = ?3
         WHERE d.day {op} ?1 AND d.day <= ?2 AND d.point_count > 0
         ORDER BY d.day"
    )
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

    /// Issue #116 and review round 2: a scan reaches only the segment gap round each key, so keys
    /// five days apart read two short windows, not the days between.
    #[test]
    fn delete_keys_distant_keys_scan_separate_windows() {
        let (g, five) = (SEGMENT_GAP_MS, 5 * 86_400_000);
        let keys = [0, 1_000, five, five + 2 * g];
        assert_eq!(
            key_windows(&keys),
            [
                (-g, 1_000 + g, &keys[..2]),
                (five - g, five + 3 * g, &keys[2..]),
            ]
        );
        assert!(key_windows(&[]).is_empty());
    }

    /// Only days with points of the source within the segment gap on both sides of a key.
    #[test]
    fn delete_keys_days_spanning_takes_days_a_key_can_split() {
        let dir = std::env::temp_dir().join(format!("trackex-spanning-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let store = crate::store::Store::open(&dir.join("hub.sqlite")).unwrap();
        // 2026-06-14T12:00:00Z.
        let key = 1_781_438_400_000_i64;
        let p = |ts: i64, offset: i32| NewPoint {
            device_id: "import".into(),
            ts_ms: ts,
            utc_offset_min: offset,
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
        // 2026-06-14 at +00:00: 300 s either side. 2026-06-15 at +14:00: 700 s either side.
        for (ts, offset) in [(-300, 0), (300, 0), (-700, 840), (700, 840)] {
            crate::store::points::insert_point(store.conn(), &p(key + ts * 1_000, offset)).unwrap();
        }
        let days = days_spanning(store.conn(), "gpx", &[key]).unwrap();
        assert_eq!(days.into_iter().collect::<Vec<_>>(), ["2026-06-14"]);
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
