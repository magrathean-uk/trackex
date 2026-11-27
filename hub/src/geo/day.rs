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
    feature_text_boxed(date, lines).0
}

/// As [`feature_text`], with the line box records kept beside it in `day_line_boxes` (layout in
/// migration 0007): each line's box, mean speed and the byte range of its coordinates in the text.
pub fn feature_text_boxed(date: &str, lines: &[Line]) -> (String, Vec<u8>) {
    if lines.is_empty() {
        return (String::new(), Vec::new());
    }
    let mut s =
        String::from(r#"{"type":"Feature","geometry":{"type":"MultiLineString","coordinates":["#);
    let ranges = push_coordinates_ranged(&mut s, lines);
    let mut boxes = Vec::with_capacity(lines.len() * LINE_BOX_BYTES);
    for (line, (start, end)) in lines.iter().zip(ranges) {
        let b = line_box(&line.coordinates).unwrap_or([f64::NAN; 4]);
        for v in b
            .into_iter()
            .chain([line.mean_speed_mps.unwrap_or(f64::NAN)])
        {
            boxes.extend_from_slice(&v.to_le_bytes());
        }
        for v in [start, end] {
            boxes.extend_from_slice(&u32::try_from(v).unwrap_or(u32::MAX).to_le_bytes());
        }
    }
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
    (s, boxes)
}

/// Bytes of one line box record in `day_line_boxes`.
const LINE_BOX_BYTES: usize = 48;

/// Appends `[[lon,lat],...],...` for every line.
pub fn push_coordinates(s: &mut String, lines: &[Line]) {
    push_coordinates_ranged(s, lines);
}

/// As [`push_coordinates`]; returns the byte range in `s` of each line's array.
fn push_coordinates_ranged(s: &mut String, lines: &[Line]) -> Vec<(usize, usize)> {
    let mut ranges = Vec::with_capacity(lines.len());
    for (i, line) in lines.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        let start = s.len();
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
        ranges.push((start, s.len()));
    }
    ranges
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
    /// Cache text, line boxes and vertex count per level; empty for a day without points.
    levels: Vec<(String, Vec<u8>, u32)>,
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
                let (text, boxes) = feature_text_boxed(&read.day, &lines);
                (text, boxes, count)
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
    for (level, (text, boxes, count)) in (0..4u8).zip(&built.levels) {
        geometry::put(conn, &built.day, level, text, *count)?;
        geometry::put_boxes(conn, &built.day, level, boxes)?;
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
/// the day is cold. The line boxes (`day_line_boxes`) decide which lines can reach the tile before
/// the geometry text is read: a day with none is not read at all, and of the others only those
/// lines' coordinates are parsed (their `source` is left empty; tiles do not use it). A row without
/// boxes, or one whose boxes do not fit its text, is parsed whole and filtered by the boxes stored
/// in it or taken from its vertices.
pub fn warm_lines_in_tile(
    conn: &Connection,
    day: &str,
    level: u8,
    (z, x, y): (u8, u32, u32),
) -> Result<Option<Vec<Line>>, StoreError> {
    if let Some(boxes) = geometry::get_boxes(conn, day, level)?
        && boxes.len() % LINE_BOX_BYTES == 0
    {
        if !geometry::has(conn, day, level)? {
            return Ok(None);
        }
        let wanted: Vec<LineBox> = boxes
            .as_chunks::<LINE_BOX_BYTES>()
            .0
            .iter()
            .map(|record| LineBox::decode(record))
            .filter(|b| b.bbox.iter().all(|v| v.is_finite()) && box_meets_tile(b.bbox, z, x, y))
            .collect();
        if wanted.is_empty() {
            return Ok(Some(Vec::new()));
        }
        let Some((text, _)) = geometry::get(conn, day, level)? else {
            return Ok(None);
        };
        let picked: Option<Vec<Line>> = wanted
            .iter()
            .map(|b| {
                let slice = text.as_bytes().get(b.start..b.end)?;
                let coordinates = Json::<Vec<[f64; 2]>>::from_bytes(slice).ok()?.0;
                Some(Line {
                    source: String::new(),
                    mean_speed_mps: b.mean_speed_mps,
                    coordinates,
                })
            })
            .collect();
        if let Some(lines) = picked {
            return Ok(Some(lines));
        }
        return Ok(filter_in_tile(parse_boxed(&text), (z, x, y)));
    }
    Ok(filter_in_tile(
        geometry::get(conn, day, level)?.and_then(|(text, _)| parse_boxed(&text)),
        (z, x, y),
    ))
}

/// One record of `day_line_boxes`.
struct LineBox {
    bbox: [f64; 4],
    mean_speed_mps: Option<f64>,
    start: usize,
    end: usize,
}

impl LineBox {
    fn decode(record: &[u8]) -> LineBox {
        let f =
            |i: usize| f64::from_le_bytes(record[i * 8..i * 8 + 8].try_into().expect("8 bytes"));
        let u = |at: usize| {
            u32::from_le_bytes(record[at..at + 4].try_into().expect("4 bytes")) as usize
        };
        let speed = f(4);
        LineBox {
            bbox: [f(0), f(1), f(2), f(3)],
            mean_speed_mps: (!speed.is_nan()).then_some(speed),
            start: u(40),
            end: u(44),
        }
    }
}

/// The parsed lines that can draw in tile `z/x/y`, by their stored box or one from their vertices.
fn filter_in_tile(
    lines: Option<Vec<(Line, Option<[f64; 4]>)>>,
    (z, x, y): (u8, u32, u32),
) -> Option<Vec<Line>> {
    Some(
        lines?
            .into_iter()
            .filter(|(line, bbox)| {
                bbox.or_else(|| line_box(&line.coordinates))
                    .is_some_and(|b| box_meets_tile(b, z, x, y))
            })
            .map(|(line, _)| line)
            .collect(),
    )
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

    #[test]
    fn tiles_a_tile_read_parses_only_lines_whose_box_reaches_the_tile() {
        // The review's input, scaled down: days of 1,000 fixes at latitudes -0.02 to -0.01 and
        // longitudes 0.060 to 0.061, read for the empty tile 13/4096/4096 next to them.
        let dir = std::env::temp_dir().join(format!("trackex-geo-boxes-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let store = Store::open(&dir.join("hub.sqlite")).unwrap();
        let p = |day: i64, i: i64, lat: f64, lon: f64| NewPoint {
            device_id: "d".into(),
            ts_ms: 1_781_420_400_000 + day * 86_400_000 + i * 20_000,
            utc_offset_min: 0,
            lat,
            lon,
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
        };
        let days = ["2026-06-14", "2026-06-15", "2026-06-16"];
        for d in 0..3 {
            for i in 0..1_000 {
                let f = i as f64 / 1_000.0;
                // Zigzag so simplification keeps every fix.
                let lat = -0.02 + 0.01 * f + if i % 2 == 0 { 0.0 } else { 0.0005 };
                insert_point(store.conn(), &p(d, i, lat, 0.060 + 0.001 * f)).unwrap();
            }
        }
        // The last day also has a line inside the tile, before a 2-hour gap.
        for i in 0..3 {
            insert_point(
                store.conn(),
                &p(2, 2_000 + i, -0.001, 0.001 + i as f64 * 0.001),
            )
            .unwrap();
        }
        for day in days {
            rebuild_day(store.conn(), day).unwrap();
        }
        let tile = (13, 4096, 4096);
        let near = warm_lines_in_tile(store.conn(), days[2], 0, tile)
            .unwrap()
            .unwrap();
        assert_eq!(near.len(), 1);
        assert_eq!(near[0].coordinates.len(), 2);
        assert_eq!(near[0].coordinates[0], [0.001, -0.001]);
        let full = cached_lines(store.conn(), days[2], 0).unwrap().0;
        assert_eq!(near[0].mean_speed_mps, full[1].mean_speed_mps);

        // Unparseable vertices in every far line: a read that parsed them would find the day
        // unreadable (None) instead of warm.
        for day in days {
            let (text, count) = geometry::get(store.conn(), day, 0).unwrap().unwrap();
            let start = text.find("[[").unwrap();
            let end = text.find("]]").unwrap();
            let broken = format!(
                "{}{}{}",
                &text[..start + 2],
                "x".repeat(end - start - 2),
                &text[end..]
            );
            geometry::put(store.conn(), day, 0, &broken, count).unwrap();
        }
        for day in &days[..2] {
            assert_eq!(
                warm_lines_in_tile(store.conn(), day, 0, tile).unwrap(),
                Some(Vec::new())
            );
        }
        let near = warm_lines_in_tile(store.conn(), days[2], 0, tile)
            .unwrap()
            .unwrap();
        assert_eq!(near.len(), 1);
        assert_eq!(near[0].coordinates[0], [0.001, -0.001]);
        // A day whose geometry was cleared is cold, whatever boxes remain.
        store
            .conn()
            .execute("DELETE FROM day_geometry WHERE day = ?1", [days[0]])
            .unwrap();
        assert_eq!(
            warm_lines_in_tile(store.conn(), days[0], 0, tile).unwrap(),
            None
        );
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The tile segments `day` draws in the tile holding `(lat, lon)` at every zoom from 2 to 16.
    fn tile_draws(conn: &Connection, day: &str, (lat, lon): (f64, f64)) -> Vec<(u8, usize)> {
        use super::super::tiles::{TileSegments, add_lines, decode_v2, encode_v2, level_for_zoom};
        let (nx, ny) = super::super::tiles::normalised(lat, lon).unwrap();
        (2..=16u8)
            .map(|z| {
                let n = f64::from(1_u32 << z);
                let (x, y) = ((nx * n) as u32, (ny * n) as u32);
                let lines = warm_lines(conn, day, level_for_zoom(z)).unwrap().unwrap();
                let mut segments = TileSegments::new();
                add_lines(&mut segments, &lines, z, x, y);
                let decoded = decode_v2(&encode_v2(z, x, y, &segments)).unwrap();
                (z, decoded.segments.len())
            })
            .collect()
    }

    /// Round 2 review: four fixes 20 s apart across the antimeridian. Taken the short way they are
    /// collinear, so simplification kept only the ends, and the tiles never draw the remaining
    /// edge across the seam: neither approach showed. The two fixes beside the crossing stay.
    #[test]
    fn tiles_both_approaches_to_the_antimeridian_draw() {
        let dir = std::env::temp_dir().join(format!("trackex-geo-seam-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let store = Store::open(&dir.join("hub.sqlite")).unwrap();
        let lat = 0.0001;
        for (i, lon) in [179.998, 179.9995, -179.9995, -179.998]
            .into_iter()
            .enumerate()
        {
            let p = NewPoint {
                device_id: "d".into(),
                ts_ms: 1_781_420_400_000 + i as i64 * 20_000,
                utc_offset_min: 0,
                lat,
                lon,
                altitude: None,
                horizontal_accuracy: 5.0,
                speed: 8.0,
                course: -1.0,
                source: Source::Phone,
                event: None,
                synthetic: false,
                break_before: false,
                keep: false,
                import_run: None,
            };
            insert_point(store.conn(), &p).unwrap();
        }
        let day = "2026-06-14";
        rebuild_day(store.conn(), day).unwrap();
        // About 167 m on each side: a pixel or more from z10 up.
        for side in [179.999, -179.999] {
            for (z, n) in tile_draws(store.conn(), day, (lat, side)) {
                if z >= 10 {
                    assert!(n > 0, "the approach at {side} is not drawn at z{z}");
                }
            }
        }
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Issue #124: a straight 20 km drive sampled every 50 m simplifies to its two ends at every
    /// level, a chord the tiles never draw (over 5 km), so the drive vanished from the map. A
    /// genuine 10 km jump between fixes stays undrawn.
    #[test]
    fn tiles_a_densely_sampled_straight_route_draws_at_every_zoom() {
        let dir = std::env::temp_dir().join(format!("trackex-geo-chord-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let store = Store::open(&dir.join("hub.sqlite")).unwrap();
        let m_per_deg = super::super::EARTH_RADIUS_M.to_radians();
        let p = |i: i64, north_m: f64| NewPoint {
            device_id: "d".into(),
            ts_ms: 1_781_420_400_000 + i * 2_500,
            utc_offset_min: 60,
            lat: 50.0 + north_m / m_per_deg,
            lon: 10.0,
            altitude: None,
            horizontal_accuracy: 5.0,
            speed: 20.0,
            course: -1.0,
            source: Source::Phone,
            event: None,
            synthetic: false,
            break_before: false,
            keep: false,
            import_run: None,
        };
        let day = "2026-06-14";
        // 0 to 20 km north, then a 10 km jump in 2.5 s and 1 km more.
        for i in 0..=400 {
            insert_point(store.conn(), &p(i, i as f64 * 50.0)).unwrap();
        }
        for i in 0..=20 {
            insert_point(store.conn(), &p(401 + i, 30_000.0 + i as f64 * 50.0)).unwrap();
        }
        rebuild_day(store.conn(), day).unwrap();
        for level in 0..4u8 {
            let lines = warm_lines(store.conn(), day, level).unwrap().unwrap();
            let longest = lines
                .iter()
                .flat_map(|l| l.coordinates.windows(2))
                .map(|w| super::super::haversine_m(w[0][1], w[0][0], w[1][1], w[1][0]))
                .filter(|&d| d < 9_000.0)
                .fold(0.0_f64, f64::max);
            assert!(
                longest <= super::super::MAX_CHORD_M,
                "level {level}: {longest} m"
            );
        }
        for at in [5_000.0, 10_000.0, 15_000.0] {
            for (z, n) in tile_draws(store.conn(), day, (50.0 + at / m_per_deg, 10.0)) {
                assert!(n > 0, "{at} m north: nothing drawn at z{z}");
            }
        }
        // Middle of the jump, at zooms whose tiles hold no fix.
        for (z, n) in tile_draws(store.conn(), day, (50.0 + 25_000.0 / m_per_deg, 10.0)) {
            if z >= 13 {
                assert_eq!(n, 0, "the jump is drawn at z{z}");
            }
        }
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
