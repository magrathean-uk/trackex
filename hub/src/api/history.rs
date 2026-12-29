//! Interface 4: `GET /v1/days`, `GET /v1/days/{date}` and `GET /v1/tracks`, each with an opaque
//! `cursor` bound to its query and a strong `ETag` (a hash of the reply body; `If-None-Match`
//! with the current tag gives 304 with no body).

use std::collections::HashMap;
use std::sync::{Arc, PoisonError};

use axum::extract::rejection::PathRejection;
use axum::extract::{Path, RawQuery, State};
use axum::http::header::{CACHE_CONTROL, CONTENT_TYPE, ETAG, IF_NONE_MATCH};
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use rusqlite::{Connection, OptionalExtension};

use super::{ApiError, ApiState, log_stderr, warm};
use crate::auth::token;
use crate::geo::day::{
    DayRead, Line, build_levels, push_coordinates, read_day, warm_lines, write_built,
};
use crate::geo::gaps::DeletedGaps;
use crate::geo::segments::summary;
use crate::geo::visits::VisitIndex;
use crate::geo::{format_utc_ms, is_year, is_year_month, json_number, parse_date};
use crate::store::StoreError;
use crate::store::geometry::{self, PointKey, StoredSummary};
use crate::store::points::NewPoint;

/// Days per `GET /v1/days` page.
pub const DAYS_PER_PAGE: usize = 366;
/// Points per `GET /v1/days/{date}` page.
pub const POINTS_PER_PAGE: usize = 5000;
/// Vertices per `GET /v1/tracks` page (a page always holds at least one day).
pub const VERTICES_PER_PAGE: u64 = 50_000;
/// Points a `GET /v1/tracks` request may rebuild cold days from, summed over the days it builds
/// (a day with more points is never built on a read). Past it a cold day is skipped and the reply
/// is partial: the background warmer builds the rest.
pub const SYNC_BUILD_POINTS: i64 = 100_000;
/// Points a `GET /v1/tracks` request may read to bring the visit index up to date. Past it (after a
/// restart, or a large import) the background indexes them and the reply is partial until it has.
pub const SYNC_VISIT_POINTS: i64 = 100_000;

/// Runs `f` in one read transaction (one WAL snapshot) on a read-only connection opened for it
/// alone: for a read that can take long. [`ApiState::with_reader`] has a single connection, which
/// the store mark of every history reply also needs, so a long read there holds all of them up.
pub(super) async fn read_apart<T, F>(state: &ApiState, f: F) -> Result<T, ApiError>
where
    T: Send + 'static,
    F: FnOnce(&Connection) -> Result<T, StoreError> + Send + 'static,
{
    let inner = Arc::clone(&state.inner);
    tokio::task::spawn_blocking(move || {
        {
            // Opened, and so migrated, before anything reads it.
            let mut store = inner.store.lock().unwrap_or_else(PoisonError::into_inner);
            if store.is_none() {
                *store = Some(
                    crate::store::Store::open(&inner.database).map_err(ApiError::unavailable)?,
                );
            }
        }
        let mut conn = super::open_reader(&inner.database).map_err(ApiError::unavailable)?;
        let read = || -> Result<T, StoreError> {
            let tx = conn.transaction()?;
            let value = f(&tx)?;
            tx.commit()?;
            Ok(value)
        };
        read().map_err(ApiError::internal)
    })
    .await
    .map_err(|_| ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "task failed"))?
}

/// `GET /v1/days?from=&to=`.
pub async fn days(
    State(state): State<ApiState>,
    headers: HeaderMap,
    RawQuery(raw): RawQuery,
) -> Response {
    let reply = async {
        let q = Query::parse(raw.as_deref())?;
        let from = q.date("from")?;
        let to = q.date("to")?;
        let (f, t) = (parse_date(&from), parse_date(&to));
        // Any span is allowed (the phone reads its whole index at once); pages bound each reply.
        if let (Some(f), Some(t)) = (f, t)
            && f > t
        {
            return Err(invalid_query("from must not follow to"));
        }
        let after = q.cursor(&format!("days|{from}|{to}"), |p| parse_date(p).is_some())?;
        // Stale days are summed in one snapshot on a read connection of its own, off the store
        // lock, so a cold page never holds up uploads, bearer checks or other reads; the sums are
        // written back in one short step that skips any day whose generation has moved since.
        let (body, computed) = read_apart(&state, move |conn| {
            days_page(conn, &from, &to, after.as_deref())
        })
        .await?;
        // The stored summaries are only a cache: the page is already computed, so a failed write
        // is logged and the next read sums those days again.
        if !computed.is_empty()
            && let Err(e) = state
                .with_store(move |store| store_summaries(store.conn(), &computed))
                .await
        {
            log_stderr(&format!(
                "trackex-hub: day summary cache write failed: {}",
                e.message
            ));
        }
        Ok(body)
    }
    .await;
    respond(reply, &headers)
}

/// `GET /v1/days/{date}`.
pub async fn day_detail(
    State(state): State<ApiState>,
    path: Result<Path<String>, PathRejection>,
    headers: HeaderMap,
    RawQuery(raw): RawQuery,
) -> Response {
    let reply = async {
        let Ok(Path(date)) = path else {
            return Err(invalid_query("the path date is not YYYY-MM-DD"));
        };
        if parse_date(&date).is_none() {
            return Err(invalid_query("the path date is not YYYY-MM-DD"));
        }
        let q = Query::parse(raw.as_deref())?;
        let position = q
            .cursor(&format!("day|{date}"), |p| detail_position(p).is_some())?
            .and_then(|p| detail_position(&p));
        // One read snapshot for the generation check and the page, off the store lock.
        state
            .with_reader(move |conn| detail_page(conn, &date, position))
            .await?
            .ok_or_else(invalid_cursor)
    }
    .await;
    respond(reply, &headers)
}

/// `GET /v1/tracks?period=all|year|month|day&at=<prefix>&level=0..3`.
pub async fn tracks(
    State(state): State<ApiState>,
    headers: HeaderMap,
    RawQuery(raw): RawQuery,
) -> Response {
    let reply = async {
        let q = Query::parse(raw.as_deref())?;
        let period = q.required("period")?;
        let at = q.get("at").map(str::to_owned);
        let (lo, hi) = match (period.as_str(), at.as_deref()) {
            ("all", None) => ("0000-00-00".to_owned(), "9999-99-99".to_owned()),
            ("year", Some(y)) if is_year(y) => (format!("{y}-01-01"), format!("{y}-12-31")),
            ("month", Some(m)) if is_year_month(m) => (format!("{m}-01"), format!("{m}-31")),
            ("day", Some(d)) if parse_date(d).is_some() => (d.to_owned(), d.to_owned()),
            _ => {
                return Err(invalid_query(
                    "period is all (no at), year (YYYY), month (YYYY-MM) or day (YYYY-MM-DD)",
                ));
            }
        };
        let level: u8 = match q.required("level")?.as_str() {
            "0" => 0,
            "1" => 1,
            "2" => 2,
            "3" => 3,
            _ => return Err(invalid_query("level is 0, 1, 2 or 3")),
        };
        let key = format!("tracks|{period}|{}|{level}", at.as_deref().unwrap_or(""));
        let after = q.cursor(&key, |p| parse_date(p).is_some())?;
        let q = TracksQuery {
            period,
            at,
            lo,
            hi,
            level,
            key,
        };
        tracks_reply(&state, q, after).await
    }
    .await;
    match reply {
        Ok(page) if page.partial => {
            warm::hurry(&state, page.unreadable);
            (
                StatusCode::OK,
                [
                    (CONTENT_TYPE, HeaderValue::from_static("application/json")),
                    (CACHE_CONTROL, HeaderValue::from_static("no-store")),
                ],
                page.body,
            )
                .into_response()
        }
        Ok(page) => respond(Ok(page.body), &headers),
        Err(e) => respond(Err(e), &headers),
    }
}

/// Walks one `GET /v1/tracks` request tries before it gives up on a validator.
const TRACKS_WALKS: usize = 3;

/// One `GET /v1/tracks` page. The store lock is held only for bounded steps: the walk over the
/// page's days (reading, never building, the cold days that fit the point budget) and each cold
/// day's write-back; the visit index is read on a connection of its own. Cold days are built outside
/// the lock and written only when their generation has not moved (the warmer's rule), so a dense
/// cold day never stalls ingest or a second request.
///
/// The walk and the visit index are read apart, so each takes the data revision it saw. When they
/// differ the page is walked again, and after [`TRACKS_WALKS`] walks it is served as partial: a
/// validated reply never pairs the lines of one revision with the counts of another.
async fn tracks_reply(
    state: &ApiState,
    q: TracksQuery,
    after: Option<String>,
) -> Result<TracksReply, ApiError> {
    let q = Arc::new(q);
    let mut budget = SYNC_BUILD_POINTS;
    let mut walks = 0;
    let (walk, index, current) = loop {
        walks += 1;
        let (walk, revision) = loop {
            let (qq, from) = (Arc::clone(&q), after.clone());
            let (walk, left, revision) = state
                .with_store(move |store| {
                    let mut budget = budget;
                    // One snapshot for the walk and its revision: another process can write.
                    let tx = store.conn().unchecked_transaction()?;
                    let walk = walk_tracks(&tx, &qq, from.as_deref(), &mut budget)?;
                    let revision = data_revision(&tx)?;
                    tx.commit()?;
                    Ok((walk, budget, revision))
                })
                .await?;
            budget = left;
            if walk.cold.is_empty() {
                break (walk, revision);
            }
            // Each read took its points off the budget, so the walk ends within it.
            for read in walk.cold {
                let built = tokio::task::spawn_blocking(move || build_levels(read))
                    .await
                    .map_err(|_| {
                        ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "task failed")
                    })?;
                state
                    .with_store(move |store| write_built(store.conn(), &built))
                    .await?;
            }
        };
        if walk.features.is_empty() {
            break (walk, None, true);
        }
        let (index, seen) = visit_index(state).await?;
        if seen.is_some_and(|seen| seen != revision) && walks < TRACKS_WALKS {
            continue;
        }
        break (walk, index, seen == Some(revision));
    };
    let mut reply = tokio::task::spawn_blocking(move || format_tracks(&q, walk, index.as_deref()))
        .await
        .map_err(|_| ApiError::new(StatusCode::INTERNAL_SERVER_ERROR, "internal", "task failed"))?;
    // Visits that may count a day already gone are served, but never as a validated reply.
    reply.partial |= !current;
    Ok(reply)
}

/// Refreshes of the visit index one request tries before it answers without a validator.
const VISIT_REFRESHES: usize = 3;

/// The visit index brought up to date on a read connection of its own, in one WAL snapshot and
/// without the store lock, so ingest and the other reads go on. One refresh at a time; a second
/// request waits for it. When the changed days hold more than [`SYNC_VISIT_POINTS`] (the index is
/// in memory, so after a restart that is the whole history) the background indexes them instead and
/// there is no index yet; a state without the background warmer reads them here.
///
/// A commit during that read is not in its snapshot, so the data revision is taken inside the
/// snapshot and compared with the current one afterwards: returned with the index is the revision
/// it was read at, or `None` when the data still moved after [`VISIT_REFRESHES`] refreshes (each
/// re-reads only the days that changed) or there is no index yet.
async fn visit_index(state: &ApiState) -> Result<(Option<Arc<VisitIndex>>, Option<i64>), ApiError> {
    let budget = if state.warmer().is_some() {
        SYNC_VISIT_POINTS
    } else {
        i64::MAX
    };
    let cache = state.visit_cache();
    let mut refresh = cache.exclusive().await;
    let mut index = None;
    for _ in 0..VISIT_REFRESHES {
        let reading = Arc::clone(&cache);
        let (read, seen, held) = read_apart(state, move |conn| {
            let read = reading.index_within(conn, budget)?;
            Ok((read, data_revision(conn)?, refresh))
        })
        .await?;
        refresh = held;
        if read.is_none() {
            warm::index_visits(state);
            return Ok((None, None));
        }
        if state.with_reader(data_revision).await? == seen {
            return Ok((read, Some(seen)));
        }
        index = read;
    }
    Ok((index, None))
}

/// The counter every change of a day's points or generation raises (migration 8).
fn data_revision(conn: &Connection) -> Result<i64, StoreError> {
    Ok(conn
        .prepare_cached("SELECT data_revision FROM tile_summary_state")?
        .query_row([], |r| r.get(0))?)
}

/// A day summary a days page summed: the day, the generation it was summed at, the summary.
type Summed = (String, i64, StoredSummary);

fn days_page(
    conn: &Connection,
    from: &str,
    to: &str,
    after: Option<&str>,
) -> Result<(String, Vec<Summed>), StoreError> {
    let mut days = geometry::day_rows(conn, from, to, after, DAYS_PER_PAGE as i64 + 1)?;
    let more = days.len() > DAYS_PER_PAGE;
    days.truncate(DAYS_PER_PAGE);
    // Days whose stored summary is missing or stale are summed from their points; the caller
    // stores them in one transaction, so a cold read costs one commit, not one per day.
    let mut computed = Vec::new();
    let mut s = String::from(r#"{"days":["#);
    for (i, row) in days.iter().enumerate() {
        let sum = match row.summary {
            Some(sum) => sum,
            None => {
                let points = geometry::day_points(conn, &row.day)?;
                let sum = summary(&points, &DeletedGaps::for_points(conn, &points)?);
                let stored = StoredSummary {
                    distance_m: sum.distance_m,
                    duration_s: sum.duration_s,
                    max_speed_mps: sum.max_speed_mps,
                    point_count: i64::try_from(sum.point_count).unwrap_or(i64::MAX),
                };
                computed.push((row.day.clone(), row.generation, stored));
                stored
            }
        };
        if i > 0 {
            s.push(',');
        }
        s.push_str(&format!(
            r#"{{"date":"{}","distance_m":{},"duration_s":{},"max_speed_mps":{},"point_count":{}}}"#,
            row.day,
            json_number(sum.distance_m),
            sum.duration_s,
            sum.max_speed_mps.map_or("null".to_owned(), json_number),
            sum.point_count,
        ));
    }
    s.push_str("],\"cursor\":");
    let key = format!("days|{from}|{to}");
    push_cursor(
        &mut s,
        &key,
        more.then(|| days.last().map(|r| r.day.clone())).flatten(),
    );
    s.push('}');
    Ok((s, computed))
}

/// Stores the summaries a days page summed, each only while its day is still at the generation
/// it was summed at (an upload or deletion since then makes it stale).
fn store_summaries(conn: &Connection, computed: &[Summed]) -> Result<(), StoreError> {
    let tx = conn.unchecked_transaction()?;
    for (day, generation, stored) in computed {
        let current: Option<i64> = tx
            .prepare_cached("SELECT generation FROM day_index WHERE day = ?1")?
            .query_row([day], |r| r.get(0))
            .optional()?;
        if current == Some(*generation) {
            geometry::put_summary(&tx, day, *generation, stored)?;
        }
    }
    tx.commit()?;
    Ok(())
}

/// A day detail cursor position, `<generation>:<point>`: the day's `day_index` generation when the
/// page before was read and the last point on it.
fn detail_position(p: &str) -> Option<(i64, PointKey)> {
    let (generation, point) = p.split_once(':')?;
    Some((generation.parse().ok()?, PointKey::parse(point)?))
}

/// One day detail page after `position`; `None` when the day changed since that position was
/// issued: an upload or deletion moved its points, so the pages would not add up to one day.
fn detail_page(
    conn: &Connection,
    date: &str,
    position: Option<(i64, PointKey)>,
) -> Result<Option<String>, StoreError> {
    let generation: i64 = conn
        .prepare_cached("SELECT generation FROM day_index WHERE day = ?1")?
        .query_row([date], |r| r.get(0))
        .optional()?
        .unwrap_or(0);
    let limit = POINTS_PER_PAGE as i64 + 1;
    let first_page = position.is_none();
    let mut points = match position {
        Some((issued, _)) if issued != generation => return Ok(None),
        Some((_, last)) => geometry::day_points_after(conn, date, &last, limit)?,
        None => geometry::day_points_page(conn, date, 0, limit)?,
    };
    let more = points.len() > POINTS_PER_PAGE;
    points.truncate(POINTS_PER_PAGE);
    mark_deleted_gaps(conn, date, &mut points, first_page)?;
    let mut s = format!(r#"{{"date":"{date}","points":["#);
    for (i, p) in points.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        push_point(&mut s, p);
    }
    s.push_str("],\"cursor\":");
    let next = points
        .last()
        .filter(|_| more)
        .map(|p| format!("{generation}:{}", PointKey::of(p).to_text()));
    push_cursor(&mut s, &format!("day|{date}"), next);
    s.push('}');
    Ok(Some(s))
}

/// The point of a source just before `(?3, ?4)` on the day `?1`: `?2` source, `?5` the earliest
/// time a point of that day can have. Bounded on both sides in the day index, so the lookup never
/// reads older history.
const PREVIOUS_ON_DAY_SQL: &str = "SELECT ts_ms, device_id FROM points INDEXED BY points_by_day
     WHERE day = ?1 AND ts_ms >= ?5 AND ts_ms <= ?3 AND source = ?2
       AND (ts_ms < ?3 OR device_id < ?4)
     ORDER BY ts_ms DESC, device_id DESC LIMIT 1";

/// The longest UTC span of one local day: UTC offsets run from -14:00 to +14:00.
const DAY_SPAN_MS: i64 = 52 * 3_600_000;

/// Sets `break_before` on each point of a day detail page whose previous point of the same source
/// on that day (on this page or an earlier one) has a tombstoned key of that source strictly
/// between them (DEC-060) or a purged run breaks their edge (issue #270,
/// `DeletedGaps::purged_within`, which also holds for two points of one time), so a client joining
/// consecutive points never draws across an undone span or a purged area. One lookup of the
/// previous point per source on a later page (the first page has none before it), one of the
/// tombstones per source and one of the runs. The previous point is the one before in reply order
/// (for one source: timestamp, then device).
fn mark_deleted_gaps(
    conn: &Connection,
    date: &str,
    points: &mut [NewPoint],
    first_page: bool,
) -> Result<(), StoreError> {
    let mut ranges: Vec<(crate::store::points::Source, i64, i64)> = Vec::new();
    // Per source, the time and install of the point before, when there is one.
    let mut previous: Vec<(crate::store::points::Source, Option<(i64, String)>)> = Vec::new();
    let mut before = conn.prepare_cached(PREVIOUS_ON_DAY_SQL)?;
    for p in points.iter() {
        match ranges.iter_mut().find(|r| r.0 == p.source) {
            Some(r) => r.2 = r.2.max(p.ts_ms),
            None => {
                let prev: Option<(i64, String)> = if first_page {
                    None
                } else {
                    before
                        .query_row(
                            rusqlite::params![
                                date,
                                p.source.as_str(),
                                p.ts_ms,
                                p.device_id,
                                p.ts_ms.saturating_sub(DAY_SPAN_MS)
                            ],
                            |r| Ok((r.get(0)?, r.get(1)?)),
                        )
                        .optional()?
                };
                let from = prev.as_ref().map_or(p.ts_ms, |prev| prev.0);
                ranges.push((p.source, from, p.ts_ms));
                previous.push((p.source, prev));
            }
        }
    }
    let mut gaps = DeletedGaps::in_ranges(conn, &ranges)?;
    if let (Some(from), Some(to)) = (
        ranges.iter().map(|r| r.1).min(),
        ranges.iter().map(|r| r.2).max(),
    ) {
        gaps = gaps.with_purged(conn, from, to)?;
    }
    for p in points.iter_mut() {
        if let Some((_, prev)) = previous.iter_mut().find(|r| r.0 == p.source) {
            if let Some((ts_ms, install)) = prev.as_ref()
                && (gaps.between(p.source, *ts_ms, p.ts_ms)
                    || gaps.purged_within([install, &p.device_id], *ts_ms, p.ts_ms))
            {
                p.break_before = true;
            }
            *prev = Some((p.ts_ms, p.device_id.clone()));
        }
    }
    Ok(())
}

fn push_point(s: &mut String, p: &NewPoint) {
    s.push_str(&format!(
        concat!(
            r#"{{"timestamp":"{}","utc_offset_min":{},"lat":{},"lon":{},"altitude":{},"#,
            r#""horizontal_accuracy":{},"speed":{},"course":{},"source":"{}","event":{},"#,
            r#""synthetic":{},"break_before":{},"keep":{}}}"#
        ),
        format_utc_ms(p.ts_ms),
        p.utc_offset_min,
        json_number(p.lat),
        json_number(p.lon),
        p.altitude.map_or("null".to_owned(), json_number),
        json_number(p.horizontal_accuracy),
        json_number(p.speed),
        json_number(p.course),
        p.source.as_str(),
        p.event
            .map_or("null".to_owned(), |e| format!("\"{}\"", e.as_str())),
        p.synthetic,
        p.break_before,
        p.keep,
    ));
}

struct TracksQuery {
    period: String,
    at: Option<String>,
    lo: String,
    hi: String,
    level: u8,
    key: String,
}

/// A `GET /v1/tracks` page: partial (no `ETag`, `no-store`) when a cold day was left out, or
/// when its visit counts could not be read at the current data revision, or not yet at all.
struct TracksReply {
    body: String,
    partial: bool,
    /// Skipped days whose rows exist but cannot be read (the warmer finds missing rows itself).
    unreadable: Vec<String>,
}

/// What one walk over a tracks page found, under the store lock.
struct TracksWalk {
    features: Vec<(String, Vec<Line>)>,
    next: Option<String>,
    partial: bool,
    unreadable: Vec<String>,
    /// Cold days within the point budget, read for a build outside the lock; the walk counted
    /// them as empty, so it went at least as far as the page will once they are built.
    cold: Vec<DayRead>,
}

/// Reads the cold `day` for a build when its `points` fit the rest of the request's `budget` (and
/// takes them off it); `None`, with nothing read, when they do not.
fn read_within(
    conn: &Connection,
    day: &str,
    points: i64,
    budget: &mut i64,
) -> Result<Option<DayRead>, StoreError> {
    if points > *budget {
        return Ok(None);
    }
    *budget -= points.max(1);
    Ok(Some(read_day(conn, day)?))
}

/// Walks the days of a page: one query steps through them with their point and vertex counts, and
/// the feature text is read only for a day that fits the page.
fn walk_tracks(
    conn: &Connection,
    q: &TracksQuery,
    cursor: Option<&str>,
    budget: &mut i64,
) -> Result<TracksWalk, StoreError> {
    let mut walk = TracksWalk {
        features: Vec::new(),
        next: None,
        partial: false,
        unreadable: Vec::new(),
        cold: Vec::new(),
    };
    let mut after = cursor.map(str::to_owned);
    let mut total = 0u64;
    let (op, lower) = geometry::lower_bound(&q.lo, cursor);
    let mut stmt = conn.prepare_cached(&geometry::track_days_sql(op))?;
    let mut days = stmt.query(rusqlite::params![lower, q.hi, q.level])?;
    while let Some(row) = days.next()? {
        let (day, points): (String, i64) = (row.get(0)?, row.get(1)?);
        let Some(count) = row.get::<_, Option<u32>>(2)? else {
            // Cold: read here for a build outside the lock, only within the point budget.
            match read_within(conn, &day, points, budget)? {
                Some(read) => walk.cold.push(read),
                None => walk.partial = true,
            }
            after = Some(day);
            continue;
        };
        let count = u64::from(count);
        if count > 0 {
            if !walk.features.is_empty() && total + count > VERTICES_PER_PAGE {
                walk.next = after;
                break;
            }
            let Some(lines) = warm_lines(conn, &day, q.level)? else {
                match read_within(conn, &day, points, budget)? {
                    Some(read) => walk.cold.push(read),
                    None => {
                        walk.partial = true;
                        walk.unreadable.push(day.clone());
                    }
                }
                after = Some(day);
                continue;
            };
            walk.features.push((day.clone(), lines));
            total += count;
        }
        after = Some(day);
    }
    Ok(walk)
}

fn format_tracks(q: &TracksQuery, walk: TracksWalk, index: Option<&VisitIndex>) -> TracksReply {
    let mut s = format!(
        r#"{{"type":"FeatureCollection","period":"{}","at":{},"level":{},"features":["#,
        q.period,
        q.at.as_deref()
            .map_or("null".to_owned(), |a| format!("\"{a}\"")),
        q.level,
    );
    for (i, (day, lines)) in walk.features.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        s.push_str(r#"{"type":"Feature","geometry":{"type":"MultiLineString","coordinates":["#);
        push_coordinates(&mut s, lines);
        s.push_str(&format!(r#"]}},"properties":{{"date":"{day}","lines":["#));
        for (j, line) in lines.iter().enumerate() {
            if j > 0 {
                s.push(',');
            }
            let visits = match (index, line.coordinates.first(), line.coordinates.last()) {
                (Some(ix), Some(a), Some(b)) => ix.visits((a[1], a[0]), (b[1], b[0])),
                _ => 1,
            };
            s.push_str(&format!(
                r#"{{"source":"{}","mean_speed_mps":{},"visits":{visits}}}"#,
                line.source,
                line.mean_speed_mps.map_or("null".to_owned(), json_number),
            ));
        }
        s.push_str("]}}");
    }
    s.push_str("],\"cursor\":");
    push_cursor(&mut s, &q.key, walk.next);
    s.push('}');
    TracksReply {
        body: s,
        partial: walk.partial,
        unreadable: walk.unreadable,
    }
}

/// A 200 JSON reply with a strong `ETag`, or 304 when `If-None-Match` holds that tag.
pub(super) fn respond(reply: Result<String, ApiError>, headers: &HeaderMap) -> Response {
    let body = match reply {
        Ok(body) => body,
        Err(e) => return e.into_response(),
    };
    let tag = format!("\"{}\"", &token::hex(&token::sha256(body.as_bytes()))[..32]);
    let etag = HeaderValue::from_str(&tag).expect("hex tag is a valid header value");
    if etag_matches(headers, &tag) {
        return (StatusCode::NOT_MODIFIED, [(ETAG, etag)]).into_response();
    }
    (
        StatusCode::OK,
        [
            (CONTENT_TYPE, HeaderValue::from_static("application/json")),
            (ETAG, etag),
        ],
        body,
    )
        .into_response()
}

/// Whether `If-None-Match` holds `tag` (or `*`), weak or strong.
pub(super) fn etag_matches(headers: &HeaderMap, tag: &str) -> bool {
    headers.get_all(IF_NONE_MATCH).iter().any(|v| {
        v.to_str().is_ok_and(|v| {
            v.split(',').any(|t| {
                let t = t.trim();
                t == "*" || t.strip_prefix("W/").unwrap_or(t) == tag
            })
        })
    })
}

fn invalid_query(message: &str) -> ApiError {
    ApiError::new(StatusCode::BAD_REQUEST, "invalid_query", message)
}

fn invalid_cursor() -> ApiError {
    ApiError::new(
        StatusCode::BAD_REQUEST,
        "invalid_cursor",
        "the cursor was not issued for this query",
    )
}

/// An opaque cursor: the hex position and a tag binding it to the query.
fn cursor_for(key: &str, position: &str) -> String {
    let mac = token::sha256(format!("{key}\n{position}").as_bytes());
    format!(
        "{}.{}",
        token::hex(position.as_bytes()),
        &token::hex(&mac)[..16]
    )
}

fn push_cursor(s: &mut String, key: &str, position: Option<String>) {
    match position {
        Some(p) => {
            s.push('"');
            s.push_str(&cursor_for(key, &p));
            s.push('"');
        }
        None => s.push_str("null"),
    }
}

/// The parsed query string; a repeated or undecodable parameter is `invalid_query`.
struct Query(HashMap<String, String>);

impl Query {
    fn parse(raw: Option<&str>) -> Result<Self, ApiError> {
        let mut map = HashMap::new();
        for pair in raw.unwrap_or("").split('&').filter(|p| !p.is_empty()) {
            let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
            let (k, v) = (decode(k)?, decode(v)?);
            if map.insert(k, v).is_some() {
                return Err(invalid_query("a query parameter is repeated"));
            }
        }
        Ok(Self(map))
    }

    fn get(&self, name: &str) -> Option<&str> {
        self.0.get(name).map(String::as_str)
    }

    fn required(&self, name: &str) -> Result<String, ApiError> {
        self.get(name)
            .map(str::to_owned)
            .ok_or_else(|| invalid_query(&format!("{name} is required")))
    }

    fn date(&self, name: &str) -> Result<String, ApiError> {
        let v = self.required(name)?;
        parse_date(&v)
            .map(|_| v)
            .ok_or_else(|| invalid_query(&format!("{name} is not a date YYYY-MM-DD")))
    }

    /// The position in `cursor`, checked against the query `key` and `valid`.
    fn cursor(&self, key: &str, valid: impl Fn(&str) -> bool) -> Result<Option<String>, ApiError> {
        let Some(c) = self.get("cursor") else {
            return Ok(None);
        };
        let (hex, _) = c.split_once('.').ok_or_else(invalid_cursor)?;
        let bytes = unhex(hex).ok_or_else(invalid_cursor)?;
        let position = String::from_utf8(bytes).map_err(|_| invalid_cursor())?;
        if cursor_for(key, &position) != c || !valid(&position) {
            return Err(invalid_cursor());
        }
        Ok(Some(position))
    }
}

fn unhex(s: &str) -> Option<Vec<u8>> {
    if s.is_empty() || !s.len().is_multiple_of(2) {
        return None;
    }
    (0..s.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(s.get(i..i + 2)?, 16).ok())
        .collect()
}

/// Percent-decoding of one query component (`+` is a space).
fn decode(s: &str) -> Result<String, ApiError> {
    let bad = || invalid_query("a query parameter is not valid percent-encoded UTF-8");
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        match b[i] {
            b'%' => {
                let h = s.get(i + 1..i + 3).ok_or_else(bad)?;
                out.push(u8::from_str_radix(h, 16).map_err(|_| bad())?);
                i += 3;
            }
            b'+' => {
                out.push(b' ');
                i += 1;
            }
            c => {
                out.push(c);
                i += 1;
            }
        }
    }
    String::from_utf8(out).map_err(|_| bad())
}

#[cfg(test)]
#[path = "history_tests.rs"]
mod history_tests;

#[cfg(test)]
mod tests {
    use super::*;

    /// The walk as it was, one lookup for the next day, one for its vertices and one for its
    /// points: the reference for what [`walk_tracks`] finds.
    fn reference_walk(
        conn: &Connection,
        q: &TracksQuery,
        cursor: Option<&str>,
        budget: &mut i64,
    ) -> TracksWalk {
        let mut walk = TracksWalk {
            features: Vec::new(),
            next: None,
            partial: false,
            unreadable: Vec::new(),
            cold: Vec::new(),
        };
        let mut after = cursor.map(str::to_owned);
        let mut total = 0;
        while let Some(day) = geometry::next_day(conn, &q.lo, &q.hi, after.as_deref()).unwrap() {
            let count = geometry::vertex_count(conn, &day, q.level).unwrap();
            let vertices = u64::from(count.unwrap_or(0));
            if vertices > 0 && !walk.features.is_empty() && total + vertices > VERTICES_PER_PAGE {
                walk.next = after;
                break;
            }
            let lines = match count {
                Some(0) => Some(Vec::new()),
                Some(_) => warm_lines(conn, &day, q.level).unwrap(),
                None => None,
            };
            match lines {
                Some(_) if vertices == 0 => {}
                Some(lines) => {
                    walk.features.push((day.clone(), lines));
                    total += vertices;
                }
                None => {
                    let points: i64 = conn
                        .query_row(
                            "SELECT point_count FROM day_index WHERE day = ?1",
                            [&day],
                            |r| r.get(0),
                        )
                        .unwrap();
                    if points <= *budget {
                        *budget -= points.max(1);
                        walk.cold.push(read_day(conn, &day).unwrap());
                    } else {
                        walk.partial = true;
                        if count.is_some() {
                            walk.unreadable.push(day.clone());
                        }
                    }
                }
            }
            after = Some(day);
        }
        walk
    }

    /// Issue #69: one query steps through a page's days, and every page is the one that separate
    /// lookups found: the same features, cursor, cold and unreadable days and point budget.
    #[test]
    fn history_a_tracks_walk_finds_what_separate_lookups_found() {
        use crate::store::Store;
        use crate::store::points::{Source, insert_point};
        let dir = std::env::temp_dir().join(format!("trackex-walk-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let store = Store::open(&dir.join("hub.sqlite")).unwrap();
        let conn = store.conn();
        let text = crate::geo::day::feature_text(
            "2026-06-01",
            &[Line {
                source: "phone".into(),
                mean_speed_mps: Some(5.0),
                coordinates: vec![[10.0, 50.0], [10.1, 50.0]],
            }],
        );
        let page = u32::try_from(VERTICES_PER_PAGE).unwrap();
        // For each day of June its points, and its stored text and vertices when built. The counts
        // are made up, so a page is full without storing its vertices.
        let days: [(i64, Option<(&str, u32)>); 14] = [
            (2, None),                     // cold before anything else
            (2, Some((&text, page + 1))),  // the first feature, larger than a page
            (2, Some(("", 0))),            // built and without a line
            (3, None),                     // cold between two pages
            (2, Some((&text, page - 10))), // fills a page but for ten vertices
            (2, Some((&text, 10))),        // fits exactly
            (2, Some(("", 0))),            // after a full page
            (4, None),                     // cold after a full page
            (2, Some((&text, 1))),         // one vertex too many: the next page
            (5, Some(("not a day", 20))),  // cannot be read
            (0, None),                     // all points deleted: no day at all
            (2, Some((&text, page - 1))),  // fits the page exactly
            (3, Some(("not a day", 9))),   // too large for the page although unreadable
            (2, None),                     // cold at the end
        ];
        for (day, (points, built)) in (0_i64..).zip(&days) {
            let first = 1_780_308_000_000 + day * 86_400_000;
            for i in 0..(*points).max(1) {
                let p = NewPoint {
                    device_id: "d".into(),
                    ts_ms: first + i * 10_000,
                    utc_offset_min: 0,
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
                insert_point(conn, &p).unwrap();
            }
            if *points == 0 {
                conn.execute("DELETE FROM points WHERE ts_ms = ?1", [first])
                    .unwrap();
            }
            if let Some((text, vertices)) = built {
                let key = format!("2026-06-{:02}", day + 1);
                geometry::put(conn, &key, 2, text, *vertices).unwrap();
            }
        }
        let query = |lo: &str, hi: &str, level: u8| TracksQuery {
            period: "all".into(),
            at: None,
            lo: lo.into(),
            hi: hi.into(),
            level,
            key: String::new(),
        };
        let mut pages = 0;
        for (lo, hi, level) in [
            ("0000-00-00", "9999-99-99", 2),
            // No day is built at this level.
            ("0000-00-00", "9999-99-99", 1),
            ("2026-06-05", "2026-06-09", 2),
            ("2026-06-11", "2026-06-11", 2),
            ("2027-01-01", "2027-12-31", 2),
        ] {
            let q = query(lo, hi, level);
            // Nothing, one day, some days and every day may be built on the read.
            for allowed in [0, 2, 7, SYNC_BUILD_POINTS] {
                let mut cursor: Option<String> = None;
                loop {
                    let (mut left, mut expected_left) = (allowed, allowed);
                    let expected = reference_walk(conn, &q, cursor.as_deref(), &mut expected_left);
                    let walk = walk_tracks(conn, &q, cursor.as_deref(), &mut left).unwrap();
                    let at = format!("{lo}..{hi} level {level}, {allowed} points, {cursor:?}");
                    let cold = |w: &TracksWalk| -> Vec<String> {
                        w.cold.iter().map(|read| read.day().to_owned()).collect()
                    };
                    assert_eq!(walk.features, expected.features, "{at}");
                    assert_eq!(walk.next, expected.next, "{at}");
                    assert_eq!(walk.partial, expected.partial, "{at}");
                    assert_eq!(walk.unreadable, expected.unreadable, "{at}");
                    assert_eq!(cold(&walk), cold(&expected), "{at}");
                    assert_eq!(left, expected_left, "{at}");
                    pages += 1;
                    cursor = walk.next;
                    if cursor.is_none() {
                        break;
                    }
                }
            }
        }
        assert_eq!(pages, 36);
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Day-detail point replies carry the purged-run breaks (issue #270) in the same break field
    /// as the tombstone rule: two Watch fixes of a day whose times span a run removed from the
    /// phone are not joined by a client either.
    #[test]
    fn history_day_points_break_across_a_purged_run() {
        use crate::store::Store;
        use crate::store::points::{Source, insert_point};
        let dir = std::env::temp_dir().join(format!("trackex-day-purged-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let store = Store::open(&dir.join("hub.sqlite")).unwrap();
        let conn = store.conn();
        let t0 = 1_781_420_400_000_i64;
        let p = |ts_ms: i64, lon: f64| NewPoint {
            device_id: "w".into(),
            ts_ms,
            utc_offset_min: 60,
            lat: 50.0,
            lon,
            altitude: None,
            horizontal_accuracy: 5.0,
            speed: 5.0,
            course: -1.0,
            source: Source::Watch,
            event: None,
            synthetic: false,
            break_before: false,
            keep: false,
            import_run: None,
        };
        for (ts, lon) in [(t0, 10.0), (t0 + 10_000, 10.001), (t0 + 20_000, 10.002)] {
            insert_point(conn, &p(ts, lon)).unwrap();
        }
        conn.execute(
            "INSERT INTO purged_run (device_id, from_ms, to_ms) VALUES ('d', ?1, ?1)",
            [t0 + 15_000],
        )
        .unwrap();
        let day = crate::store::points::day_key(t0, 60);
        let mut points = geometry::day_points_page(conn, &day, 0, 10).unwrap();
        mark_deleted_gaps(conn, &day, &mut points, true).unwrap();
        let breaks: Vec<bool> = points.iter().map(|p| p.break_before).collect();
        assert_eq!(breaks, [false, false, true]);
        // A later page starting at the third fix still breaks it from the page before.
        let mut page = geometry::day_points_page(conn, &day, 2, 10).unwrap();
        mark_deleted_gaps(conn, &day, &mut page, false).unwrap();
        assert!(page[0].break_before);
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A request whose client hung up goes on reading the history it began with. The next request
    /// waits for that read to end, so an older day never replaces the one it has just indexed.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn history_a_dropped_request_never_brings_back_a_deleted_days_visits() {
        use crate::store::Store;
        use crate::store::points::{Source, insert_point};
        use std::sync::mpsc;
        use std::time::Duration;
        let dir = std::env::temp_dir().join(format!("trackex-visit-drop-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("hub.sqlite");
        // 09:00 local on 2026-06-14 and 2026-06-16, the same place on both days.
        for ts_ms in [1_781_420_400_000_i64, 1_781_593_200_000] {
            let p = NewPoint {
                device_id: "d".into(),
                ts_ms,
                utc_offset_min: 60,
                lat: 50.0,
                lon: 10.0,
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
            insert_point(Store::open(&db).unwrap().conn(), &p).unwrap();
        }
        let state = ApiState::with_clock(db.clone(), Arc::new(|| 0));
        // The first request stops after the first day; whoever reads a day next takes its time.
        let (reached, first_day) = mpsc::channel();
        let (go_on, released) = mpsc::channel::<()>();
        *state.visit_cache().after_day.lock().unwrap() = Some(Box::new(move || {
            if reached.send(()).is_ok() && released.recv().is_err() {
                std::thread::sleep(Duration::from_millis(100));
            }
        }));
        let dropped = tokio::spawn({
            let state = state.clone();
            async move { visit_index(&state).await.map(|_| ()) }
        });
        tokio::task::spawn_blocking(move || first_day.recv().map(|()| first_day))
            .await
            .unwrap()
            .unwrap();
        dropped.abort();
        crate::api::delete::delete_day(Store::open(&db).unwrap().conn_mut(), "2026-06-16").unwrap();
        let next = tokio::spawn({
            let state = state.clone();
            async move { visit_index(&state).await }
        });
        tokio::time::sleep(Duration::from_millis(300)).await;
        go_on.send(()).unwrap();
        drop(go_on);
        let (index, current) = next.await.unwrap().unwrap();
        assert!(current.is_some());
        assert_eq!(
            index.unwrap().visits((50.0, 10.0), (50.0, 10.0)),
            1,
            "the deleted day still counts as a visit"
        );
        *state.visit_cache().after_day.lock().unwrap() = None;
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Round 2 verify (medium): the visit index is read in one snapshot of the read connection.
    /// A deletion committed while that read is under way is not in it, so the page counted a
    /// visit of a day already gone and carried a validator a client could revalidate against.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn history_visits_read_before_a_deletion_never_get_a_validator() {
        use crate::store::Store;
        use crate::store::points::{Source, insert_point};
        let dir = std::env::temp_dir().join(format!("trackex-visit-rev-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("hub.sqlite");
        let p = |ts_ms: i64, lon: f64, source: Source| NewPoint {
            device_id: "d".into(),
            ts_ms,
            utc_offset_min: 60,
            lat: 50.0,
            lon,
            altitude: None,
            horizontal_accuracy: 5.0,
            speed: 5.0,
            course: -1.0,
            source,
            event: None,
            synthetic: false,
            break_before: false,
            keep: false,
            import_run: None,
        };
        // 09:00 local on 2026-06-10 (elsewhere), 2026-06-14 (the page) and 2026-06-16 (a watch
        // day at both of the page's ends, so the page's line counts two visits).
        let day_ms = 86_400_000;
        let a = 1_781_420_400_000_i64;
        {
            let store = Store::open(&db).unwrap();
            let conn = store.conn();
            insert_point(conn, &p(a - 4 * day_ms, 12.0, Source::Phone)).unwrap();
            for (t, source) in [(a, Source::Phone), (a + 2 * day_ms, Source::Watch)] {
                insert_point(conn, &p(t, 10.0, source)).unwrap();
                insert_point(conn, &p(t + 20_000, 10.001, source)).unwrap();
            }
            crate::geo::day::rebuild_day(conn, "2026-06-14").unwrap();
        }
        let state = ApiState::with_clock(db.clone(), std::sync::Arc::new(|| 0));
        // The watch day is deleted, and committed, after the refresh read the first day.
        let deleting = db.clone();
        *state.visit_cache().after_day.lock().unwrap() = Some(Box::new(move || {
            let mut store = Store::open(&deleting).unwrap();
            crate::api::delete::delete_day(store.conn_mut(), "2026-06-16").unwrap();
        }));
        let q = TracksQuery {
            period: "day".into(),
            at: Some("2026-06-14".into()),
            lo: "2026-06-14".into(),
            hi: "2026-06-14".into(),
            level: 0,
            key: "tracks|day|2026-06-14|0".into(),
        };
        let reply = tracks_reply(&state, q, None).await.unwrap();
        *state.visit_cache().after_day.lock().unwrap() = None;
        assert!(reply.body.contains(r#""visits":1"#), "{}", reply.body);
        assert!(
            !reply.partial,
            "a fresh refresh read the deletion: validated"
        );

        // A commit during every refresh: the counts are served without a validator. A new day
        // first, so the first refresh reads a day and the hook runs.
        insert_point(
            Store::open(&db).unwrap().conn(),
            &p(a + 9 * day_ms, 11.0, Source::Phone),
        )
        .unwrap();
        let deleting = db.clone();
        let mut next = a + 10 * day_ms;
        *state.visit_cache().after_day.lock().unwrap() = Some(Box::new(move || {
            let store = Store::open(&deleting).unwrap();
            insert_point(store.conn(), &p(next, 11.0, Source::Phone)).unwrap();
            next += day_ms;
        }));
        let q = TracksQuery {
            period: "day".into(),
            at: Some("2026-06-14".into()),
            lo: "2026-06-14".into(),
            hi: "2026-06-14".into(),
            level: 0,
            key: "tracks|day|2026-06-14|0".into(),
        };
        let reply = tracks_reply(&state, q, None).await.unwrap();
        *state.visit_cache().after_day.lock().unwrap() = None;
        assert!(
            reply.partial,
            "visits read while the data kept moving carry no validator"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn history_cursor_is_bound_to_its_query_and_position() {
        let q = |c: &str| Query::parse(Some(&format!("cursor={c}"))).unwrap();
        let c = cursor_for("days|2026-01-01|2026-12-31", "2026-03-01");
        let ok = q(&c).cursor("days|2026-01-01|2026-12-31", |_| true);
        assert_eq!(ok.unwrap().as_deref(), Some("2026-03-01"));
        let other = q(&c).cursor("days|2026-01-01|2026-12-30", |_| true);
        assert_eq!(other.unwrap_err().code, "invalid_cursor");
        let forged = format!(
            "{}{}",
            token::hex(b"2026-04-01"),
            &c[c.find('.').unwrap()..]
        );
        let forged = q(&forged).cursor("days|2026-01-01|2026-12-31", |_| true);
        assert_eq!(forged.unwrap_err().code, "invalid_cursor");
        for bad in ["", "zz", "abc.def", "."] {
            let r = q(bad).cursor("days|2026-01-01|2026-12-31", |_| true);
            assert_eq!(r.unwrap_err().code, "invalid_cursor", "{bad}");
        }
    }

    #[test]
    fn history_query_rejects_repeats_and_bad_encoding() {
        assert_eq!(
            Query::parse(Some("a=1&a=2")).err().unwrap().code,
            "invalid_query"
        );
        assert_eq!(
            Query::parse(Some("a=%zz")).err().unwrap().code,
            "invalid_query"
        );
        let q = Query::parse(Some("from=2026%2D06%2D14")).unwrap();
        assert_eq!(q.get("from"), Some("2026-06-14"));
    }
}
