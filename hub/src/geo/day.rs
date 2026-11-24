//! Per-day simplified geometry: built from the stored points at all four levels and cached in
//! `day_geometry` as a GeoJSON Feature without `visits` (visits depend on every other day, so
//! they are added when a reply is formed). Ingest clears a day's rows; the day endpoints rebuild
//! them on a read, and the background warmer ([`warm_step`]) rebuilds them for the route tiles,
//! which never build ([`warm_lines`]).

use axum::Json;
use rusqlite::{Connection, OptionalExtension, params};
use serde::Deserialize;

use crate::store::StoreError;
use crate::store::geometry;
use crate::store::points::NewPoint;

use super::gaps::DeletedGaps;
use super::segments::{displayed, mean_speed, segments};
use super::simplify::simplify;
use super::tiles::{box_meets_tile, line_box};
use super::{TOLERANCES_M, json_number};

/// One drawn line of a day: a segment simplified at one level.
#[derive(Clone, Debug, PartialEq)]
pub struct Line {
    pub source: String,
    pub mean_speed_mps: Option<f64>,
    /// `[lon, lat]` vertices.
    pub coordinates: Vec<[f64; 2]>,
}

/// The lines of one day at `level`, one per segment of two or more displayed points; `gaps` holds
/// the tombstoned keys between them.
pub fn day_lines(points: &[NewPoint], gaps: &DeletedGaps, level: u8) -> Vec<Line> {
    let tolerance = TOLERANCES_M[usize::from(level)];
    let shown = displayed(points);
    segments(points, &shown, gaps)
        .into_iter()
        .filter(|seg| seg.len() >= 2)
        .map(|seg| Line {
            source: points[seg[0]].source.as_str().to_owned(),
            mean_speed_mps: mean_speed(points, &seg),
            coordinates: simplify(points, &seg, tolerance)
                .into_iter()
                .map(|i| [points[i].lon, points[i].lat])
                .collect(),
        })
        .collect()
}

/// The cache text of a day's lines: a GeoJSON Feature whose lines carry no `visits` but each its
/// `bbox` (`[min lon, min lat, max lon, max lat]`, so a tile read skips a line nowhere near it
/// without walking its vertices); empty when the day has no line.
pub fn feature_text(date: &str, lines: &[Line]) -> String {
    if lines.is_empty() {
        return String::new();
    }
    let mut s =
        String::from(r#"{"type":"Feature","geometry":{"type":"MultiLineString","coordinates":["#);
    push_coordinates(&mut s, lines);
    s.push_str(r#"]},"properties":{"date":""#);
    s.push_str(date);
    s.push_str(r#"","lines":["#);
    for (i, line) in lines.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        s.push_str(r#"{"source":""#);
        s.push_str(&line.source);
        s.push_str(r#"","mean_speed_mps":"#);
        s.push_str(&line.mean_speed_mps.map_or("null".to_owned(), json_number));
        if let Some(b) = line_box(&line.coordinates) {
            s.push_str(r#","bbox":["#);
            s.push_str(&b.map(json_number).join(","));
            s.push(']');
        }
        s.push('}');
    }
    s.push_str("]}}");
    s
}

/// Appends `[[lon,lat],...],...` for every line.
pub fn push_coordinates(s: &mut String, lines: &[Line]) {
    for (i, line) in lines.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        s.push('[');
        for (j, [lon, lat]) in line.coordinates.iter().enumerate() {
            if j > 0 {
                s.push(',');
            }
            s.push('[');
            s.push_str(&json_number(*lon));
            s.push(',');
            s.push_str(&json_number(*lat));
            s.push(']');
        }
        s.push(']');
    }
}

#[derive(Deserialize)]
struct CachedFeature {
    geometry: CachedGeometry,
    properties: CachedProperties,
}

#[derive(Deserialize)]
struct CachedGeometry {
    coordinates: Vec<Vec<[f64; 2]>>,
}

#[derive(Deserialize)]
struct CachedProperties {
    lines: Vec<CachedLine>,
}

#[derive(Deserialize)]
struct CachedLine {
    source: String,
    mean_speed_mps: Option<f64>,
    /// Absent in rows written before boxes were kept.
    #[serde(default)]
    bbox: Option<[f64; 4]>,
}

/// Parses cache text written by [`feature_text`]; `None` when it is not such text.
pub fn parse_feature(text: &str) -> Option<Vec<Line>> {
    Some(
        parse_boxed(text)?
            .into_iter()
            .map(|(line, _)| line)
            .collect(),
    )
}

/// As [`parse_feature`], each line with its stored box (`None` in an older row).
fn parse_boxed(text: &str) -> Option<Vec<(Line, Option<[f64; 4]>)>> {
    if text.is_empty() {
        return Some(Vec::new());
    }
    let f = Json::<CachedFeature>::from_bytes(text.as_bytes()).ok()?.0;
    if f.geometry.coordinates.len() != f.properties.lines.len() {
        return None;
    }
    Some(
        f.properties
            .lines
            .into_iter()
            .zip(f.geometry.coordinates)
            .map(|(l, coordinates)| {
                let line = Line {
                    source: l.source,
                    mean_speed_mps: l.mean_speed_mps,
                    coordinates,
                };
                (line, l.bbox)
            })
            .collect(),
    )
}

/// Rebuilds all four levels of `day` from its stored points, all or nothing (a savepoint, so it
/// also works inside a caller's transaction); a day without points loses its rows. Deletion
/// (interface 5) calls this for every affected day.
pub fn rebuild_day(conn: &Connection, day: &str) -> Result<(), StoreError> {
    conn.execute_batch("SAVEPOINT rebuild_day")?;
    match write_levels(conn, day) {
        Ok(()) => {
            conn.execute_batch("RELEASE rebuild_day")?;
            Ok(())
        }
        Err(e) => {
            let _ = conn.execute_batch("ROLLBACK TO rebuild_day; RELEASE rebuild_day");
            Err(e)
        }
    }
}

fn write_levels(conn: &Connection, day: &str) -> Result<(), StoreError> {
    put_levels(conn, &build_levels(read_day(conn, day)?))
}

/// A day's points and deleted gaps with the generation they were read at: what a build needs,
/// read under the store lock so the build itself can run outside it.
pub struct DayRead {
    day: String,
    generation: Option<i64>,
    points: Vec<NewPoint>,
    /// `None` for a day without points.
    gaps: Option<DeletedGaps>,
}

/// The four levels of a day built from a [`DayRead`], ready to be written back.
pub struct DayBuilt {
    day: String,
    generation: Option<i64>,
    /// Cache text and vertex count per level; empty for a day without points.
    levels: Vec<(String, u32)>,
}

fn day_generation(conn: &Connection, day: &str) -> Result<Option<i64>, StoreError> {
    Ok(conn
        .query_row(
            "SELECT generation FROM day_index WHERE day = ?1",
            params![day],
            |r| r.get(0),
        )
        .optional()?)
}

/// Reads what building `day` needs (call under the store lock).
pub fn read_day(conn: &Connection, day: &str) -> Result<DayRead, StoreError> {
    let points = geometry::day_points(conn, day)?;
    let gaps = if points.is_empty() {
        None
    } else {
        Some(DeletedGaps::for_points(conn, &points)?)
    };
    Ok(DayRead {
        day: day.to_owned(),
        generation: day_generation(conn, day)?,
        points,
        gaps,
    })
}

/// Simplifies and serialises the four levels of a read day; touches no store.
pub fn build_levels(read: DayRead) -> DayBuilt {
    let levels = match &read.gaps {
        None => Vec::new(),
        Some(gaps) => (0..4u8)
            .map(|level| {
                let lines = day_lines(&read.points, gaps, level);
                let vertices: usize = lines.iter().map(|l| l.coordinates.len()).sum();
                let count = u32::try_from(vertices).unwrap_or(u32::MAX);
                (feature_text(&read.day, &lines), count)
            })
            .collect(),
    };
    DayBuilt {
        day: read.day,
        generation: read.generation,
        levels,
    }
}

fn put_levels(conn: &Connection, built: &DayBuilt) -> Result<(), StoreError> {
    geometry::clear_day(conn, &built.day)?;
    for (level, (text, count)) in (0..4u8).zip(&built.levels) {
        geometry::put(conn, &built.day, level, text, *count)?;
    }
    Ok(())
}

/// Writes a build back, all or nothing, when the day's generation is still the one it was read
/// at; false (nothing written) when an ingest, deletion or tombstone changed the day meanwhile,
/// whose own warmer nudge brings it back.
pub fn write_built(conn: &Connection, built: &DayBuilt) -> Result<bool, StoreError> {
    if day_generation(conn, &built.day)? != built.generation {
        return Ok(false);
    }
    conn.execute_batch("SAVEPOINT write_built")?;
    match put_levels(conn, built) {
        Ok(()) => {
            conn.execute_batch("RELEASE write_built")?;
            Ok(true)
        }
        Err(e) => {
            let _ = conn.execute_batch("ROLLBACK TO write_built; RELEASE write_built");
            Err(e)
        }
    }
}

/// The next day the background warmer builds, read under the store lock: `hint` when it is still
/// cold, otherwise the newest cold day below `before`; `None` when there is none.
pub fn next_cold(
    conn: &Connection,
    hint: Option<&str>,
    before: Option<&str>,
) -> Result<Option<NextCold>, StoreError> {
    let (day, hinted) = match hint {
        Some(day) if !(0..4u8).all(|level| matches!(warm_lines(conn, day, level), Ok(Some(_)))) => {
            (day.to_owned(), true)
        }
        _ => match geometry::cold_days(conn, before, 1)?.pop() {
            Some(day) => (day, false),
            None => return Ok(None),
        },
    };
    let read = read_day(conn, &day)
        .inspect_err(|e| crate::api::log_stderr(&format!("trackex-hub: warming a day failed: {e}")))
        .ok();
    Ok(Some(NextCold { day, hinted, read }))
}

/// A day [`next_cold`] picked.
pub struct NextCold {
    pub day: String,
    /// Picked from a hint, not from the cold list (so the pass does not move below it).
    pub hinted: bool,
    /// `None` when reading it failed (logged; the pass skips it).
    pub read: Option<DayRead>,
}

/// The cached lines of `day` at `level` and their vertex count, rebuilding the day first when
/// its rows were cleared by an ingest or cannot be read.
pub fn cached_lines(
    conn: &Connection,
    day: &str,
    level: u8,
) -> Result<(Vec<Line>, u32), StoreError> {
    if let Some((text, count)) = geometry::get(conn, day, level)?
        && let Some(lines) = parse_feature(&text)
    {
        return Ok((lines, count));
    }
    rebuild_day(conn, day)?;
    Ok(geometry::get(conn, day, level)?
        .and_then(|(text, count)| parse_feature(&text).map(|lines| (lines, count)))
        .unwrap_or((Vec::new(), 0)))
}

/// The cached lines of `day` at `level`, never building: `None` when the day is cold (its rows
/// were cleared and the warmer has not rebuilt them yet, or they cannot be read).
pub fn warm_lines(
    conn: &Connection,
    day: &str,
    level: u8,
) -> Result<Option<Vec<Line>>, StoreError> {
    Ok(geometry::get(conn, day, level)?.and_then(|(text, _)| parse_feature(&text)))
}

/// The cached lines of `day` at `level` that can draw in tile `z/x/y`, never building: `None` when
/// the day is cold. A line whose box misses the tile is dropped before any of its vertices is
/// projected (a row without boxes has them taken from its vertices).
pub fn warm_lines_in_tile(
    conn: &Connection,
    day: &str,
    level: u8,
    (z, x, y): (u8, u32, u32),
) -> Result<Option<Vec<Line>>, StoreError> {
    let Some(lines) = geometry::get(conn, day, level)?.and_then(|(text, _)| parse_boxed(&text))
    else {
        return Ok(None);
    };
    Ok(Some(
        lines
            .into_iter()
            .filter(|(line, bbox)| {
                bbox.or_else(|| line_box(&line.coordinates))
                    .is_some_and(|b| box_meets_tile(b, z, x, y))
            })
            .map(|(line, _)| line)
            .collect(),
    ))
}

/// What one [`warm_step`] did.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct WarmStep {
    /// Days rebuilt.
    pub built: usize,
    /// The last day the step looked at (built or failed): the next step of the pass continues
    /// below it. `None` when the step found no cold day, which ends the pass.
    pub last: Option<String>,
}

/// One bounded step of the background warmer: rebuilds first every `hinted` day whose rows are
/// missing or unreadable, then cold days below `before` (newest first) until `max_days` were
/// looked at or `budget` has passed. A day that fails to build is logged and skipped for the rest
/// of the pass, so one bad day never stalls the others.
pub fn warm_step(
    conn: &Connection,
    hinted: &[String],
    before: Option<&str>,
    max_days: usize,
    budget: std::time::Duration,
) -> Result<WarmStep, StoreError> {
    let started = std::time::Instant::now();
    let mut step = WarmStep::default();
    for day in hinted {
        if (0..4u8).all(|level| matches!(warm_lines(conn, day, level), Ok(Some(_)))) {
            continue;
        }
        match rebuild_day(conn, day) {
            Ok(()) => step.built += 1,
            Err(e) => crate::api::log_stderr(&format!("trackex-hub: warming a day failed: {e}")),
        }
    }
    for day in geometry::cold_days(conn, before, max_days)? {
        if step.last.is_some() && started.elapsed() >= budget {
            break;
        }
        step.last = Some(day.clone());
        if let Err(e) = rebuild_day(conn, &day) {
            crate::api::log_stderr(&format!("trackex-hub: warming a day failed: {e}"));
            continue;
        }
        step.built += 1;
    }
    Ok(step)
}

/// The vertex count of `day` at `level`, rebuilding the day first when its rows were cleared.
pub fn vertex_count(conn: &Connection, day: &str, level: u8) -> Result<u32, StoreError> {
    if let Some(count) = geometry::vertex_count(conn, day, level)? {
        return Ok(count);
    }
    rebuild_day(conn, day)?;
    Ok(geometry::vertex_count(conn, day, level)?.unwrap_or(0))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::Store;
    use crate::store::points::{NewPoint, Source, insert_point};

    #[test]
    fn history_rebuild_day_works_alone_and_inside_a_transaction() {
        let dir = std::env::temp_dir().join(format!("trackex-geo-day-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut store = Store::open(&dir.join("hub.sqlite")).unwrap();
        let p = |i: i64| NewPoint {
            device_id: "d".into(),
            ts_ms: 1_781_420_400_000 + i * 20_000,
            utc_offset_min: 60,
            lat: 50.0,
            lon: 10.0 + i as f64 * 0.001,
            altitude: None,
            horizontal_accuracy: 5.0,
            speed: 5.0,
            course: -1.0,
            source: Source::Phone,
            event: None,
            synthetic: false,
            break_before: false,
            keep: false,
            import_run: None,
        };
        for i in 0..3 {
            insert_point(store.conn(), &p(i)).unwrap();
        }
        rebuild_day(store.conn(), "2026-06-14").unwrap();
        let (lines, count) = cached_lines(store.conn(), "2026-06-14", 0).unwrap();
        assert_eq!((lines.len(), count), (1, 2));
        assert_eq!(lines[0].source, "phone");
        assert_eq!(
            parse_feature(&feature_text("2026-06-14", &lines)),
            Some(lines)
        );

        let tx = store.conn_mut().transaction().unwrap();
        tx.execute("DELETE FROM points", []).unwrap();
        rebuild_day(&tx, "2026-06-14").unwrap();
        tx.commit().unwrap();
        assert_eq!(geometry::get(store.conn(), "2026-06-14", 0).unwrap(), None);
        assert_eq!(vertex_count(store.conn(), "2026-06-14", 3).unwrap(), 0);
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn history_a_build_outside_the_lock_is_not_written_over_a_changed_day() {
        let dir = std::env::temp_dir().join(format!("trackex-geo-built-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let store = Store::open(&dir.join("hub.sqlite")).unwrap();
        let p = |i: i64| NewPoint {
            device_id: "d".into(),
            ts_ms: 1_781_420_400_000 + i * 20_000,
            utc_offset_min: 60,
            lat: 50.0,
            lon: 10.0 + i as f64 * 0.001,
            altitude: None,
            horizontal_accuracy: 5.0,
            speed: 5.0,
            course: -1.0,
            source: Source::Phone,
            event: None,
            synthetic: false,
            break_before: false,
            keep: false,
            import_run: None,
        };
        let day = "2026-06-14";
        for i in 0..3 {
            insert_point(store.conn(), &p(i)).unwrap();
        }
        // Read under the lock; an ingest lands while the build runs outside it.
        let read = read_day(store.conn(), day).unwrap();
        insert_point(store.conn(), &p(3)).unwrap();
        let stale = build_levels(read);
        assert!(!write_built(store.conn(), &stale).unwrap());
        assert_eq!(geometry::get(store.conn(), day, 0).unwrap(), None);

        let next = next_cold(store.conn(), None, None).unwrap().unwrap();
        assert_eq!((next.day.as_str(), next.hinted), (day, false));
        let built = build_levels(next.read.unwrap());
        assert!(write_built(store.conn(), &built).unwrap());
        assert_eq!(cached_lines(store.conn(), day, 0).unwrap().1, 2);
        let text = geometry::get(store.conn(), day, 0).unwrap().unwrap().0;
        assert!(text.contains(r#""bbox":[10,50,10.00"#), "{text}");
        assert!(next_cold(store.conn(), Some(day), None).unwrap().is_none());
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
