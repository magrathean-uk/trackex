//! Interface 4: `GET /v1/days`, `GET /v1/days/{date}` and `GET /v1/tracks`, each with an opaque
//! `cursor` bound to its query and a strong `ETag` (a hash of the reply body; `If-None-Match`
//! with the current tag gives 304 with no body).

use std::collections::HashMap;

use axum::extract::rejection::PathRejection;
use axum::extract::{Path, RawQuery, State};
use axum::http::header::{CACHE_CONTROL, CONTENT_TYPE, ETAG, IF_NONE_MATCH};
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use rusqlite::{Connection, OptionalExtension};

use super::{ApiError, ApiState, log_stderr};
use crate::auth::token;
use crate::geo::day::{Line, push_coordinates, rebuild_day, warm_lines};
use crate::geo::gaps::DeletedGaps;
use crate::geo::segments::summary;
use crate::geo::visits::VisitCache;
use crate::geo::{format_utc_ms, is_year, is_year_month, json_number, parse_date};
use crate::store::StoreError;
use crate::store::geometry::{self, StoredSummary};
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
        state
            .with_store(move |store| days_page(store.conn(), &from, &to, after.as_deref()))
            .await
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
        state
            .with_store(move |store| {
                // One read snapshot for the generation check and the page.
                let tx = store.conn_mut().transaction()?;
                let page = detail_page(&tx, &date, position)?;
                tx.commit()?;
                Ok(page)
            })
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
        let cache = state.visit_cache();
        state
            .with_store(move |store| {
                let page = TracksQuery {
                    period: &period,
                    at: at.as_deref(),
                    lo: &lo,
                    hi: &hi,
                    level,
                    key: &key,
                };
                tracks_page(store.conn(), &cache, &page, after.as_deref())
            })
            .await
    }
    .await;
    match reply {
        Ok(page) if page.partial => {
            state.nudge_warmer(page.unreadable);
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

fn days_page(
    conn: &Connection,
    from: &str,
    to: &str,
    after: Option<&str>,
) -> Result<String, StoreError> {
    let mut days = geometry::day_rows(conn, from, to, after, DAYS_PER_PAGE as i64 + 1)?;
    let more = days.len() > DAYS_PER_PAGE;
    days.truncate(DAYS_PER_PAGE);
    // Days whose stored summary is missing or stale are summed from their points and stored in
    // one transaction, so a cold read costs one commit, not one per day.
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
                computed.push((row.day.as_str(), row.generation, stored));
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
    // The stored summaries are only a cache: the page is already computed, so a failed write is
    // logged and the next read sums those days again.
    if !computed.is_empty()
        && let Err(e) = store_summaries(conn, &computed)
    {
        log_stderr(&format!("trackex-hub: day summary cache write failed: {e}"));
    }
    s.push_str("],\"cursor\":");
    let key = format!("days|{from}|{to}");
    push_cursor(
        &mut s,
        &key,
        more.then(|| days.last().map(|r| r.day.clone())).flatten(),
    );
    s.push('}');
    Ok(s)
}

fn store_summaries(
    conn: &Connection,
    computed: &[(&str, i64, StoredSummary)],
) -> Result<(), StoreError> {
    let tx = conn.unchecked_transaction()?;
    for (day, generation, stored) in computed {
        geometry::put_summary(&tx, day, *generation, stored)?;
    }
    tx.commit()?;
    Ok(())
}

/// A day detail cursor position, `<offset>:<generation>`: the points already returned and the
/// day's `day_index` generation when they were.
fn detail_position(p: &str) -> Option<(i64, i64)> {
    let (offset, generation) = p.split_once(':')?;
    let parse = |n: &str| n.parse::<u64>().ok().and_then(|n| i64::try_from(n).ok());
    Some((parse(offset)?, parse(generation)?))
}

/// One day detail page after `position`; `None` when the day changed since that position was
/// issued (an upload or deletion moved its points), so the offset no longer means the same rows.
fn detail_page(
    conn: &Connection,
    date: &str,
    position: Option<(i64, i64)>,
) -> Result<Option<String>, StoreError> {
    let generation: i64 = conn
        .prepare_cached("SELECT generation FROM day_index WHERE day = ?1")?
        .query_row([date], |r| r.get(0))
        .optional()?
        .unwrap_or(0);
    let offset = match position {
        Some((_, issued)) if issued != generation => return Ok(None),
        Some((offset, _)) => offset,
        None => 0,
    };
    let mut points = geometry::day_points_page(conn, date, offset, POINTS_PER_PAGE as i64 + 1)?;
    let more = points.len() > POINTS_PER_PAGE;
    points.truncate(POINTS_PER_PAGE);
    mark_deleted_gaps(conn, date, &mut points)?;
    let mut s = format!(r#"{{"date":"{date}","points":["#);
    for (i, p) in points.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        push_point(&mut s, p);
    }
    s.push_str("],\"cursor\":");
    let next = format!(
        "{}:{generation}",
        offset.saturating_add(points.len() as i64)
    );
    push_cursor(&mut s, &format!("day|{date}"), more.then_some(next));
    s.push('}');
    Ok(Some(s))
}

/// Sets `break_before` on each point of a day detail page whose previous point of the same source
/// on that day (on this page or an earlier one) has a tombstoned key of that source between them
/// (DEC-060), so a client joining consecutive points never draws across an undone span. One
/// lookup of the previous point and one of the tombstones per source on the page. The previous
/// point is the one before in reply order (for one source: timestamp, then device), so a point
/// sharing its timestamp with the last one of the page before is not split from it.
fn mark_deleted_gaps(
    conn: &Connection,
    date: &str,
    points: &mut [NewPoint],
) -> Result<(), StoreError> {
    let mut ranges: Vec<(crate::store::points::Source, i64, i64)> = Vec::new();
    let mut before = conn.prepare_cached(
        "SELECT max(ts_ms) FROM points WHERE day = ?1 AND source = ?2
         AND (ts_ms < ?3 OR (ts_ms = ?3 AND device_id < ?4))",
    )?;
    for p in points.iter() {
        match ranges.iter_mut().find(|r| r.0 == p.source) {
            Some(r) => r.2 = r.2.max(p.ts_ms),
            None => {
                let prev: Option<i64> = before.query_row(
                    rusqlite::params![date, p.source.as_str(), p.ts_ms, p.device_id],
                    |r| r.get(0),
                )?;
                ranges.push((p.source, prev.unwrap_or(p.ts_ms), p.ts_ms));
            }
        }
    }
    let gaps = DeletedGaps::in_ranges(conn, &ranges)?;
    let mut previous: Vec<(crate::store::points::Source, i64)> = ranges
        .iter()
        .map(|&(source, from, _)| (source, from))
        .collect();
    for p in points.iter_mut() {
        if let Some(prev) = previous.iter_mut().find(|r| r.0 == p.source) {
            if prev.1 < p.ts_ms && gaps.between(p.source, prev.1, p.ts_ms) {
                p.break_before = true;
            }
            prev.1 = p.ts_ms;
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

struct TracksQuery<'a> {
    period: &'a str,
    at: Option<&'a str>,
    lo: &'a str,
    hi: &'a str,
    level: u8,
    key: &'a str,
}

/// A `GET /v1/tracks` page: partial (no `ETag`, `no-store`) when a cold day was left out.
struct TracksReply {
    body: String,
    partial: bool,
    /// Skipped days whose rows exist but cannot be read (the warmer finds missing rows itself).
    unreadable: Vec<String>,
}

/// Rebuilds the cold `day` when its points fit the rest of the request's `budget` (and takes
/// them off it); false, with nothing built, when they do not.
fn build_within(conn: &Connection, day: &str, budget: &mut i64) -> Result<bool, StoreError> {
    let points: i64 = conn
        .prepare_cached("SELECT point_count FROM day_index WHERE day = ?1")?
        .query_row([day], |r| r.get(0))
        .optional()?
        .unwrap_or(0);
    if points > *budget {
        return Ok(false);
    }
    *budget -= points;
    rebuild_day(conn, day)?;
    Ok(true)
}

fn tracks_page(
    conn: &Connection,
    cache: &VisitCache,
    q: &TracksQuery<'_>,
    cursor: Option<&str>,
) -> Result<TracksReply, StoreError> {
    let mut after = cursor.map(str::to_owned);
    let mut features: Vec<(String, Vec<Line>)> = Vec::new();
    let mut total = 0u64;
    let mut next = None;
    let mut budget = SYNC_BUILD_POINTS;
    let mut unreadable = Vec::new();
    let mut partial = false;
    while let Some(day) = geometry::next_day(conn, q.lo, q.hi, after.as_deref())? {
        let mut count = geometry::vertex_count(conn, &day, q.level)?;
        if count.is_none() {
            // Cold: built here only within the request's point budget.
            if !build_within(conn, &day, &mut budget)? {
                partial = true;
                after = Some(day);
                continue;
            }
            count = Some(geometry::vertex_count(conn, &day, q.level)?.unwrap_or(0));
        }
        let count = u64::from(count.unwrap_or(0));
        if count > 0 {
            if !features.is_empty() && total + count > VERTICES_PER_PAGE {
                next = after;
                break;
            }
            let lines = match warm_lines(conn, &day, q.level)? {
                Some(lines) => lines,
                None if build_within(conn, &day, &mut budget)? => {
                    warm_lines(conn, &day, q.level)?.unwrap_or_default()
                }
                None => {
                    partial = true;
                    unreadable.push(day.clone());
                    after = Some(day);
                    continue;
                }
            };
            features.push((day.clone(), lines));
            total += count;
        }
        after = Some(day);
    }
    let index = if features.is_empty() {
        None
    } else {
        Some(cache.index(conn)?)
    };
    let mut s = format!(
        r#"{{"type":"FeatureCollection","period":"{}","at":{},"level":{},"features":["#,
        q.period,
        q.at.map_or("null".to_owned(), |a| format!("\"{a}\"")),
        q.level,
    );
    for (i, (day, lines)) in features.iter().enumerate() {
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
            let visits = match (
                index.as_ref(),
                line.coordinates.first(),
                line.coordinates.last(),
            ) {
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
    push_cursor(&mut s, q.key, next);
    s.push('}');
    Ok(TracksReply {
        body: s,
        partial,
        unreadable,
    })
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
mod tests {
    use super::*;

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
