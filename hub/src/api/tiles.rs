//! `GET /v1/tiles/{z}/{x}/{y}` (v1.1): one 512-pixel Web Mercator route tile of the all-time map,
//! built only from the cached per-day geometry (`day_geometry`), never from raw points, so the
//! phone's zone filtering, deletions and tombstone breaks hold exactly as in `GET /v1/tracks`.
//!
//! The strong `ETag` is a hash of the tile key, the payload format and every (day, generation)
//! with a box touching the tile, read from the `day_bounds` R*Tree and `day_index` alone (the
//! boxes, one per day and 1/8-degree cell of its points, are kept at write time, never taken on a
//! read): a 304 and a current stored tile cost one indexed query and no build, and a tile with no
//! track near it finds no day and returns the 8-byte empty payload at once, unstored. A tile whose
//! days are near but draw nothing in it (vertices rounding to one pixel, lines outside it) is built
//! and comes out empty; it is not stored either, so every unconditional read builds it again. A
//! build reads the touching days in spread order and stops at its work budget: 4,000,000 draws or
//! 8,000,000 units of projected vertices and visited tiles, whichever comes first. The stored
//! tiles stay within 20,000 rows and 64 MiB of payload, the tiles stored longest ago going first
//! (`store::tiles`).
//!
//! A read never builds day geometry: the background warmer (`api::warm`) keeps it built after
//! every ingest, deletion and migration. When a day the build reaches is still cold, the reply
//! carries the warm days only, without an `ETag` and with `Cache-Control: no-store`, so no client
//! or cache keeps it as final; it is not stored, and the warmer is nudged.
//!
//! The store lock is held only to look the tile up and to keep a finished one. A tile that is not
//! stored is drawn in one snapshot on a read connection of its own, so uploads, bearer checks and
//! stored tiles go on meanwhile, and it is kept only while its days are still at the generations it
//! was drawn from.
//!
//! The payload format is chosen by the query: none or `v=1` is payload v1 (segments only), `v=2`
//! payload v2 (each segment with its newest day and speed band). The hub builds and stores v2 and
//! serves v1 as its segments alone; the `ETag` covers the version, so the two never share a tag.

use axum::extract::rejection::PathRejection;
use axum::extract::{Path, RawQuery, State};
use axum::http::header::{CACHE_CONTROL, CONTENT_TYPE, ETAG};
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use rusqlite::Connection;
use tokio::sync::Semaphore;

use super::history::{etag_matches, read_apart};
use super::{ApiError, ApiState, log_stderr, warm};
use crate::auth::token;
use crate::geo::day::warm_lines_in_tile;
use crate::geo::tiles::{
    FORMAT_VERSION, FORMAT_VERSION_V2, TileSegments, add_lines, decode_v2, empty_payload_version,
    encode_v2, level_for_zoom, spread_order, v1_from_v2,
};
use crate::geo::{FIRST_DATE, json_number, parse_date};
use crate::store::tiles::{self, MAX_ZOOM, MIN_ZOOM};
use crate::store::{StoreError, geometry};

/// Tiles drawn at once. Each takes a processor and its own segment table for up to a few seconds,
/// and the phone asks for four at a time; a small machine keeps the rest for everything else.
static DRAWING: Semaphore = Semaphore::const_new(2);

/// `GET /v1/tiles/{z}/{x}/{y}`.
pub async fn tile(
    State(state): State<ApiState>,
    path: Result<Path<(String, String, String)>, PathRejection>,
    RawQuery(query): RawQuery,
    headers: HeaderMap,
) -> Response {
    let Some((z, x, y)) = path.ok().and_then(|Path((z, x, y))| parse_key(&z, &x, &y)) else {
        return ApiError::new(
            StatusCode::BAD_REQUEST,
            "invalid_query",
            "z is 2..16 and x and y are 0..2^z-1, in decimal",
        )
        .into_response();
    };
    let Some(version) = parse_version(query.as_deref()) else {
        return ApiError::new(
            StatusCode::BAD_REQUEST,
            "invalid_query",
            "the only query is v=1 or v=2",
        )
        .into_response();
    };
    let found = state
        .with_store(move |store| {
            let conn = store.conn();
            let days = tiles::touching(conn, z, x, y)?;
            let tag = validator(version, z, x, y, &days);
            if etag_matches(&headers, &tag) {
                return Ok(Some((tag, None)));
            }
            let stored_tag = stored_validator(&tag, version, (z, x, y), &days);
            Ok(stored(conn, (z, x, y), &days, &stored_tag, version)?
                .map(|payload| (tag, Some(Built::Final(payload)))))
        })
        .await;
    let reply = match found {
        Ok(Some(found)) => Ok(found),
        Ok(None) => draw_apart(&state, (z, x, y), version)
            .await
            .map(|(tag, built)| (tag, Some(built))),
        Err(e) => Err(e),
    };
    let (tag, built) = match reply {
        Ok(r) => r,
        Err(e) => return e.into_response(),
    };
    let etag = HeaderValue::from_str(&tag).expect("hex tag is a valid header value");
    let octets = HeaderValue::from_static("application/octet-stream");
    match built {
        None => (StatusCode::NOT_MODIFIED, [(ETAG, etag)]).into_response(),
        Some(Built::Final(body)) => {
            (StatusCode::OK, [(CONTENT_TYPE, octets), (ETAG, etag)], body).into_response()
        }
        Some(Built::Partial { body, unreadable }) => {
            warm::hurry(&state, unreadable);
            let no_store = HeaderValue::from_static("no-store");
            (
                StatusCode::OK,
                [(CONTENT_TYPE, octets), (CACHE_CONTROL, no_store)],
                body,
            )
                .into_response()
        }
    }
}

/// Draws tile `z/x/y` in one snapshot on a read connection of its own and keeps it in a short store
/// step. The tag belongs to that snapshot, not to the lookup before it, so it names exactly the
/// days the payload was drawn from.
async fn draw_apart(
    state: &ApiState,
    (z, x, y): (u8, u32, u32),
    version: u32,
) -> Result<(String, Built), ApiError> {
    let turn = DRAWING.acquire().await.expect("never closed");
    let (tag, built, keep) = read_apart(state, move |conn| {
        // It goes with the drawing, which carries on after a client that hung up.
        let _turn = turn;
        let days = tiles::touching(conn, z, x, y)?;
        let tag = validator(version, z, x, y, &days);
        let stored_tag = stored_validator(&tag, version, (z, x, y), &days);
        // Another request may have drawn it while this one waited for its turn.
        if let Some(payload) = stored(conn, (z, x, y), &days, &stored_tag, version)? {
            return Ok((tag, Built::Final(payload), None));
        }
        let built = draw(conn, (z, x, y), &days, TileSegments::new())?;
        let keep = match &built {
            Built::Final(payload) => Some((stored_tag, payload.clone())),
            Built::Partial { .. } => None,
        };
        Ok((tag, built.into_version(version), keep))
    })
    .await?;
    // The stored tile is only a cache: a failed write is logged and the next read draws it again.
    if let Some((stored_tag, payload)) = keep
        && let Err(e) = state
            .with_store(move |store| keep_drawn(store.conn(), (z, x, y), &stored_tag, &payload))
            .await
    {
        log_stderr(&format!(
            "trackex-hub: tile cache write failed: {}",
            e.message
        ));
    }
    Ok((tag, built))
}

/// `GET /v1/tiles/summary` (additive): what a client drawing from tiles needs instead of the
/// whole-history tracks read, as a small JSON object with a strong `ETag` (304 on a match). Keys,
/// in order: `revision`, a hash of the builder revision and the hub's data revision, which moves
/// whenever any tile validator can move (a client revalidates its tiles only when it changed, and
/// the warmer building geometry does not move it); `deletions`, the hub's deletion sequence, which
/// never falls; `days`, the listed days (days with points, less any whose level-3 geometry is
/// built and empty) as `{first, span, bits}` (`first` the earliest listed day, `span` the days
/// from it to the last inclusive, `bits` the base64 of a bitmap in which bit `i` of the stream,
/// byte `i / 8` least significant bit first, is set when day `first + i` is listed), or null with
/// none; `day_count`; `vertices`, the level-3 vertices of the built days (a cold day counts none
/// until the warmer builds it); `points`, the stored points; `cold`, the days with points and no
/// level-3 geometry; and `bounds`, `{west, south, east, north}` in degrees around every day's point
/// boxes (up to about 0.6 degrees wider than the points), taken from the root node of the
/// `day_bounds` R*Tree, or null with no points.
///
/// The `ETag` comes from the one `tile_summary_state` row, so a 304 reads nothing else. A 200 reads
/// the day index (index only, one pass) and one R*Tree node, never the boxes or any geometry
/// text, and its body is at most [`SUMMARY_MAX_BYTES`] (about 0.6 MB at the widest span the store
/// can hold, 0001-01-01 to 9999-12-31).
///
/// A day before 0001-01-01, which only an older hub stored, is left out of every count and of the
/// day list: the phone's calendar cannot name it, and it refuses a summary that does.
pub async fn summary(
    State(state): State<ApiState>,
    RawQuery(query): RawQuery,
    headers: HeaderMap,
) -> Response {
    if query.as_deref().is_some_and(|q| !q.is_empty()) {
        return ApiError::new(
            StatusCode::BAD_REQUEST,
            "invalid_query",
            "the tile summary takes no query",
        )
        .into_response();
    }
    let reply = state
        .with_store(move |store| {
            let conn = store.conn();
            let counters = summary_state(conn)?;
            let tag = summary_tag(&counters);
            if etag_matches(&headers, &tag) {
                return Ok((tag, None, 0));
            }
            let (body, cold) = summary_body(conn, &counters)?;
            Ok((tag, Some(body), cold))
        })
        .await;
    let (tag, body, cold) = match reply {
        Ok(r) => r,
        Err(e) => return e.into_response(),
    };
    // Whoever asks is about to draw the map, and cannot trust the day list until nothing is cold.
    if cold > 0 {
        warm::hurry(&state, Vec::new());
    }
    let etag = HeaderValue::from_str(&tag).expect("hex tag is a valid header value");
    match body {
        None => (StatusCode::NOT_MODIFIED, [(ETAG, etag)]).into_response(),
        Some(body) if body.len() > SUMMARY_MAX_BYTES => {
            log_stderr(&format!(
                "trackex-hub: tile summary of {} bytes exceeds {SUMMARY_MAX_BYTES}",
                body.len()
            ));
            ApiError::new(
                StatusCode::INTERNAL_SERVER_ERROR,
                "internal",
                "internal error; retry later",
            )
            .into_response()
        }
        Some(body) => (
            StatusCode::OK,
            [
                (CONTENT_TYPE, HeaderValue::from_static("application/json")),
                (ETAG, etag),
            ],
            body,
        )
            .into_response(),
    }
}

/// The most a `GET /v1/tiles/summary` body may hold (the phone reads at most 4 MiB).
pub(crate) const SUMMARY_MAX_BYTES: usize = 1 << 20;

/// The counters of migration 8: data revision, geometry revision, deletions.
struct SummaryState {
    data: i64,
    geometry: i64,
    deletions: i64,
}

/// The query of [`summary_state`]: the one counter row.
const SUMMARY_STATE_SQL: &str =
    "SELECT data_revision, geometry_revision, deletions FROM tile_summary_state";

fn summary_state(conn: &Connection) -> Result<SummaryState, StoreError> {
    Ok(conn.prepare_cached(SUMMARY_STATE_SQL)?.query_row([], |r| {
        Ok(SummaryState {
            data: r.get(0)?,
            geometry: r.get(1)?,
            deletions: r.get(2)?,
        })
    })?)
}

/// The first 32 hex characters of the SHA-256 of `text`.
fn hash32(text: &str) -> String {
    token::hex(&token::sha256(text.as_bytes()))[..32].to_owned()
}

/// The summary's strong validator: moves with any change of the counters.
fn summary_tag(c: &SummaryState) -> String {
    format!(
        "\"{}\"",
        hash32(&format!(
            "summary|v2|r{BUILD_REVISION}|{}|{}|{}",
            c.data, c.geometry, c.deletions
        ))
    )
}

/// The `days` bitmap of the listed day numbers (days since 1970, any order): the earliest, the
/// span to the latest inclusive and the bits, least significant bit first; `None` without a day.
fn day_bitmap(days: &[i64]) -> Option<(i64, usize, Vec<u8>)> {
    let first = *days.iter().min()?;
    let last = *days.iter().max()?;
    let span = usize::try_from(last - first).ok()? + 1;
    let mut bits = vec![0u8; span.div_ceil(8)];
    for d in days {
        let i = usize::try_from(d - first).expect("not below the earliest");
        bits[i / 8] |= 1 << (i % 8);
    }
    Some((first, span, bits))
}

/// Standard base64 with padding.
fn base64(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let n = chunk
            .iter()
            .enumerate()
            .fold(0u32, |n, (i, &b)| n | u32::from(b) << (16 - 8 * i));
        for i in 0..4 {
            if i <= chunk.len() {
                out.push(char::from(ALPHABET[(n >> (18 - 6 * i) & 63) as usize]));
            } else {
                out.push('=');
            }
        }
    }
    out
}

/// The `GET /v1/tiles/summary` body at the counters `c`, and its count of cold days.
fn summary_body(conn: &Connection, c: &SummaryState) -> Result<(String, u64), StoreError> {
    let (mut listed, mut first_day) = (Vec::new(), None::<(i64, String)>);
    let (mut vertices, mut points, mut cold) = (0u64, 0u64, 0u64);
    let mut stmt = conn.prepare_cached(
        "SELECT d.day, d.point_count, g.vertex_count FROM day_index d
         LEFT JOIN day_geometry g ON g.day = d.day AND g.level = 3
         WHERE d.point_count > 0 AND d.day >= ?1 ORDER BY d.day",
    )?;
    let mut rows = stmt.query([FIRST_DATE])?;
    while let Some(row) = rows.next()? {
        let day: String = row.get(0)?;
        let point_count: i64 = row.get(1)?;
        let count: Option<i64> = row.get(2)?;
        points += u64::try_from(point_count).unwrap_or(0);
        match count {
            None => cold += 1,
            Some(n) => vertices += u64::try_from(n).unwrap_or(0),
        }
        if count == Some(0) {
            continue;
        }
        let Some(number) = parse_date(&day) else {
            continue;
        };
        if first_day.as_ref().is_none_or(|(n, _)| number < *n) {
            first_day = Some((number, day));
        }
        listed.push(number);
    }
    let revision = hash32(&format!("summary-revision|r{BUILD_REVISION}|{}", c.data));
    let mut s = format!(
        r#"{{"revision":"{revision}","deletions":{},"days":"#,
        c.deletions
    );
    match (day_bitmap(&listed), first_day) {
        (Some((_, span, bits)), Some((_, first))) => s.push_str(&format!(
            r#"{{"first":"{first}","span":{span},"bits":"{}"}}"#,
            base64(&bits)
        )),
        _ => s.push_str("null"),
    }
    s.push_str(&format!(
        r#","day_count":{},"vertices":{vertices},"points":{points},"cold":{cold},"bounds":"#,
        listed.len()
    ));
    match tiles::root_bounds(conn)? {
        Some(b) => {
            let lat = |v: f64| v.clamp(-90.0, 90.0);
            let lon = |v: f64| v.clamp(-180.0, 180.0);
            s.push_str(&format!(
                r#"{{"west":{},"south":{},"east":{},"north":{}}}"#,
                json_number(lon(b.min_lon)),
                json_number(lat(b.min_lat)),
                json_number(lon(b.max_lon)),
                json_number(lat(b.max_lat)),
            ));
        }
        None => s.push_str("null"),
    }
    s.push('}');
    Ok((s, cold))
}

/// A tile payload: final (every day it reached was warm) or partial (some were cold).
#[derive(Debug, PartialEq)]
enum Built {
    Final(Vec<u8>),
    /// Built from the warm days only; `unreadable` holds the cold days whose rows exist but could
    /// not be read (the warmer finds missing rows itself).
    Partial {
        body: Vec<u8>,
        unreadable: Vec<String>,
    },
}

impl Built {
    /// The payload in format `version`: v2 as built, v1 its segments alone.
    fn into_version(self, version: u32) -> Self {
        if version == FORMAT_VERSION_V2 {
            return self;
        }
        let v1 = |body: Vec<u8>| v1_from_v2(&body).expect("the hub's own v2 payload decodes");
        match self {
            Built::Final(body) => Built::Final(v1(body)),
            Built::Partial { body, unreadable } => Built::Partial {
                body: v1(body),
                unreadable,
            },
        }
    }
}

/// The payload version the query asks for: none or `v=1` is 1, `v=2` is 2; anything else none.
fn parse_version(query: Option<&str>) -> Option<u32> {
    match query {
        None | Some("") | Some("v=1") => Some(FORMAT_VERSION),
        Some("v=2") => Some(FORMAT_VERSION_V2),
        _ => None,
    }
}

/// `z/x/y` in plain decimal (at most 5 digits each) within the served range.
fn parse_key(z: &str, x: &str, y: &str) -> Option<(u8, u32, u32)> {
    let num = |s: &str| -> Option<u32> {
        (!s.is_empty() && s.len() <= 5 && s.bytes().all(|b| b.is_ascii_digit()))
            .then(|| s.parse().ok())
            .flatten()
    };
    let z = u8::try_from(num(z)?).ok()?;
    if !(MIN_ZOOM..=MAX_ZOOM).contains(&z) {
        return None;
    }
    let (x, y) = (num(x)?, num(y)?);
    let n = 1u32 << z;
    (x < n && y < n).then_some((z, x, y))
}

/// Revision of the tile builder inside a payload version, part of every validator: a build rule
/// change makes every stored tile and every phone's cached tag stale at once. Revision 3: the v2
/// speed bin and weight bytes, spread day order, thinning by weight and the 16 384-segment cap;
/// 4: the work budget on projected vertices and visited tiles, and tiles that draw nothing are
/// not stored (migration 10 clears the tiles revision 3 built); 5: a segment walked both ways is
/// one segment with both draws in its weight, and the day geometry keeps sharp corners and short
/// hops at the coarse levels (M5, M6).
/// Revision 6 stops a walk at the last unit of work. Older tiles no longer match their tag
/// and are drawn again on their next read.
pub(crate) const BUILD_REVISION: u32 = 6;

/// The strong validator of tile `z/x/y` in payload format `version` over the (day, generation)
/// pairs that touch it.
fn validator(version: u32, z: u8, x: u32, y: u32, days: &[(String, i64)]) -> String {
    let mut s = format!("tile|{version}|r{BUILD_REVISION}|{z}|{x}|{y}");
    for (day, generation) in days {
        s.push_str(&format!("|{day}:{generation}"));
    }
    format!("\"{}\"", &token::hex(&token::sha256(s.as_bytes()))[..32])
}

/// The validator the store keeps tile `z/x/y` under, payload v2's, where `tag` is the one of format
/// `version` over the same days. Both hold for the snapshot `days` was read in, no longer.
fn stored_validator(
    tag: &str,
    version: u32,
    (z, x, y): (u8, u32, u32),
    days: &[(String, i64)],
) -> String {
    if version == FORMAT_VERSION_V2 {
        tag.to_owned()
    } else {
        validator(FORMAT_VERSION_V2, z, x, y, days)
    }
}

/// The payload of tile `z/x/y` in format `version` without drawing: empty when no day touches it, the
/// stored one when its validator is `stored_tag`; `None` when the tile has to be drawn.
fn stored(
    conn: &Connection,
    (z, x, y): (u8, u32, u32),
    days: &[(String, i64)],
    stored_tag: &str,
    version: u32,
) -> Result<Option<Vec<u8>>, StoreError> {
    if days.is_empty() {
        return Ok(Some(empty_payload_version(version)));
    }
    // A stored row that is not a well-formed payload v2 is drawn again; making v1 of it checks that too.
    Ok(tiles::get(conn, z, x, y)?
        .filter(|(tag, _)| tag == stored_tag)
        .and_then(|(_, payload)| {
            if version == FORMAT_VERSION_V2 {
                decode_v2(&payload).is_some().then_some(payload)
            } else {
                v1_from_v2(&payload)
            }
        }))
}

/// The payload v2 of tile `z/x/y` drawn into `segments` (an empty build with its draw and work
/// budget) from the days' built geometry at the zoom's level, the days in `spread_order` (newest
/// first, then spread over every age) until the work budget, thinned by weight. Never builds a day:
/// a cold day is skipped and makes the payload partial. Writes nothing ([`keep_drawn`]).
fn draw(
    conn: &Connection,
    (z, x, y): (u8, u32, u32),
    days: &[(String, i64)],
    mut segments: TileSegments,
) -> Result<Built, StoreError> {
    let level = level_for_zoom(z);
    let mut cold = false;
    let mut unreadable = Vec::new();
    let mut order = spread_order(days.len());
    for offset in order.by_ref() {
        let (day, _) = &days[days.len() - 1 - offset];
        segments.begin_day(day);
        let Some(lines) = warm_lines_in_tile(conn, day, level, (z, x, y))? else {
            cold = true;
            if geometry::has(conn, day, level)? {
                unreadable.push(day.clone());
            }
            continue;
        };
        if !add_lines(&mut segments, &lines, z, x, y) {
            break;
        }
    }
    // The work budget ended the loop early: the days it did not reach still decide whether the
    // payload is final, so each is tested for warmth (rows only, no geometry text read).
    for offset in order {
        let (day, _) = &days[days.len() - 1 - offset];
        if !geometry::is_warm(conn, day, level)? {
            cold = true;
            if geometry::has(conn, day, level)? {
                unreadable.push(day.clone());
            }
        }
    }
    let payload = encode_v2(z, x, y, &segments);
    if cold {
        return Ok(Built::Partial {
            body: payload,
            unreadable,
        });
    }
    Ok(Built::Final(payload))
}

/// Stores a drawn final payload v2 while the days that touch the tile still give `tag`: an upload
/// or a deletion since it was drawn has moved them, and what it drew must not come back.
fn keep_drawn(
    conn: &Connection,
    (z, x, y): (u8, u32, u32),
    tag: &str,
    payload: &[u8],
) -> Result<(), StoreError> {
    // A tile nothing drew on is not kept (issue #128): it would add a row per browsed key to the
    // cache and every snapshot, and building it again stops at the line boxes.
    if payload == empty_payload_version(FORMAT_VERSION_V2) {
        return Ok(());
    }
    let days = tiles::touching(conn, z, x, y)?;
    if validator(FORMAT_VERSION_V2, z, x, y, &days) != tag {
        return Ok(());
    }
    tiles::put(conn, z, x, y, tag, payload)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tiles_key_is_decimal_within_range() {
        assert_eq!(parse_key("2", "0", "3"), Some((2, 0, 3)));
        assert_eq!(parse_key("16", "65535", "0"), Some((16, 65535, 0)));
        for (z, x, y) in [
            ("1", "0", "0"),
            ("17", "0", "0"),
            ("2", "4", "0"),
            ("2", "0", "4"),
            ("2", "+1", "0"),
            ("2", "-1", "0"),
            ("2", "", "0"),
            ("02", "0", "000001"),
            ("2", "1.0", "0"),
        ] {
            assert_eq!(parse_key(z, x, y), None, "{z}/{x}/{y}");
        }
    }

    #[test]
    fn tiles_version_comes_from_the_query() {
        assert_eq!(parse_version(None), Some(1));
        assert_eq!(parse_version(Some("")), Some(1));
        assert_eq!(parse_version(Some("v=1")), Some(1));
        assert_eq!(parse_version(Some("v=2")), Some(2));
        for q in ["v=3", "v=02", "V=2", "v=2&v=1", "x=1", "v="] {
            assert_eq!(parse_version(Some(q)), None, "{q}");
        }
    }

    /// Round 2 review: the builder's output rules changed (work budget, empty tiles not kept)
    /// without a new revision, so a tile cached or held by a phone under a version-9 tag kept
    /// answering 304 while a rebuild could differ under the same tag. Revision 3 was version 9's.
    #[test]
    fn tiles_validators_differ_from_the_version_9_builder() {
        let days = [("2026-01-01".to_owned(), 3)];
        let old = |s: &str| format!("\"{}\"", &token::hex(&token::sha256(s.as_bytes()))[..32]);
        for version in [1, 2] {
            assert_ne!(
                validator(version, 5, 1, 2, &days),
                old(&format!("tile|{version}|r3|5|1|2|2026-01-01:3"))
            );
        }
        let c = SummaryState {
            data: 7,
            geometry: 8,
            deletions: 9,
        };
        assert_ne!(summary_tag(&c), old("summary|v2|r3|7|8|9"));
    }

    #[test]
    fn tiles_validator_follows_days_and_generations() {
        let a = validator(1, 5, 1, 2, &[("2026-01-01".into(), 3)]);
        assert_eq!(a, validator(1, 5, 1, 2, &[("2026-01-01".into(), 3)]));
        assert_ne!(a, validator(1, 5, 1, 2, &[("2026-01-01".into(), 4)]));
        assert_ne!(a, validator(1, 5, 1, 3, &[("2026-01-01".into(), 3)]));
        assert_ne!(a, validator(1, 5, 1, 2, &[]));
        assert_ne!(a, validator(2, 5, 1, 2, &[("2026-01-01".into(), 3)]));
        assert_eq!(a.len(), 34);
    }

    #[test]
    fn tiles_summary_base64_matches_rfc_4648_vectors() {
        for (input, expected) in [
            ("", ""),
            ("f", "Zg=="),
            ("fo", "Zm8="),
            ("foo", "Zm9v"),
            ("foob", "Zm9vYg=="),
            ("fooba", "Zm9vYmE="),
            ("foobar", "Zm9vYmFy"),
        ] {
            assert_eq!(base64(input.as_bytes()), expected);
        }
        assert_eq!(base64(&[0xfb, 0xff]), "+/8=");
    }

    #[test]
    fn tiles_summary_bitmap_sets_bit_i_of_byte_i_div_8_low_bit_first() {
        assert_eq!(day_bitmap(&[]), None);
        assert_eq!(day_bitmap(&[100]), Some((100, 1, vec![1])));
        // Days 100, 102, 109 (any order): bits 0, 2, 9 of 10.
        assert_eq!(
            day_bitmap(&[109, 100, 102]),
            Some((100, 10, vec![0b0000_0101, 0b0000_0010]))
        );
        let (_, span, bits) = day_bitmap(&[0, 8]).unwrap();
        assert_eq!((span, bits), (9, vec![1, 1]));
    }

    use crate::geo::day::{build_levels, next_cold, write_built};
    use crate::geo::tiles::normalised;
    use crate::store::Store;
    use crate::store::points::{NewPoint, Source, insert_point};
    use rusqlite::{StatementStatus, params};

    fn temp_store(tag: &str) -> (Store, std::path::PathBuf) {
        let dir =
            std::env::temp_dir().join(format!("trackex-api-tiles-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        (Store::open(&dir.join("hub.sqlite")).unwrap(), dir)
    }

    /// `n` phone points of `day` (UTC, offset 0), 0.001 degrees apart going east from `(lat, lon)`.
    fn put_day(conn: &Connection, day: &str, lat: f64, lon: f64, n: i64) {
        let noon = parse_date(day).unwrap() * 86_400_000 + 43_200_000;
        for i in 0..n {
            let p = NewPoint {
                device_id: "d".into(),
                ts_ms: noon + i * 20_000,
                utc_offset_min: 0,
                lat,
                lon: lon + i as f64 * 0.001,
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
            assert!(insert_point(conn, &p).unwrap());
        }
    }

    /// The z16 tile holding the middle of a 5-point track from `(50, 10)`.
    fn tile_key() -> (u8, u32, u32) {
        let (nx, ny) = normalised(50.0, 10.002).unwrap();
        (16, (nx * 65_536.0) as u32, (ny * 65_536.0) as u32)
    }

    /// Builds every cold day with the warmer's own steps.
    fn warm_all(conn: &Connection) {
        while let Some(next) = next_cold(conn, None, None).unwrap() {
            assert!(write_built(conn, &build_levels(next.read.unwrap())).unwrap());
        }
    }

    /// What a read of the tile does, on one connection: the stored payload, or one drawn into
    /// `segments` and kept.
    fn payload_within(
        conn: &Connection,
        key: (u8, u32, u32),
        days: &[(String, i64)],
        tag: &str,
        segments: TileSegments,
    ) -> Result<Built, StoreError> {
        if let Some(payload) = stored(conn, key, days, tag, FORMAT_VERSION_V2)? {
            return Ok(Built::Final(payload));
        }
        let built = draw(conn, key, days, segments)?;
        if let Built::Final(payload) = &built {
            keep_drawn(conn, key, tag, payload)?;
        }
        Ok(built)
    }

    fn one_draw() -> TileSegments {
        TileSegments::with_draw_limit(1)
    }

    /// Issue #129: a build stopped by its work budget, not its draws, is final and stored like
    /// one stopped by its draws, the same on every build (the days in spread order), and its
    /// validator still answers 304-worthy reads from the store; a cold day it never reached
    /// still makes it partial.
    #[test]
    fn tiles_a_build_stopped_by_its_work_budget_is_final_and_repeatable() {
        let (store, dir) = temp_store("work");
        let conn = store.conn();
        let days = ["2026-06-10", "2026-06-11", "2026-06-12", "2026-06-13"];
        for day in days {
            put_day(conn, day, 50.0, 10.0, 5);
        }
        warm_all(conn);
        let (z, x, y) = tile_key();
        let touching = tiles::touching(conn, z, x, y).unwrap();
        let tag = validator(FORMAT_VERSION_V2, z, x, y, &touching);
        // Six units: the five vertices of the first day read and one more.
        let budget = || TileSegments::with_limits(usize::MAX, 6);
        let Built::Final(first) =
            payload_within(conn, (z, x, y), &touching, &tag, budget()).unwrap()
        else {
            panic!("all warm: final");
        };
        let decoded = decode_v2(&first).unwrap();
        assert_eq!(decoded.days, [days[3]], "only the newest day was reached");
        assert_eq!(
            tiles::get(conn, z, x, y).unwrap().unwrap(),
            (tag.clone(), first.clone())
        );
        conn.execute("DELETE FROM tiles", []).unwrap();
        let again = payload_within(conn, (z, x, y), &touching, &tag, budget()).unwrap();
        assert_eq!(again, Built::Final(first));

        conn.execute("DELETE FROM tiles", []).unwrap();
        crate::store::geometry::clear_day(conn, days[1]).unwrap();
        let built = payload_within(conn, (z, x, y), &touching, &tag, budget()).unwrap();
        assert!(matches!(built, Built::Partial { .. }), "{built:?}");
        assert!(tiles::get(conn, z, x, y).unwrap().is_none());
        drop(store);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// A stored tile serves both formats from one row: v2 its own bytes, v1 the same segments alone. A row that is
    /// malformed, or kept under another tag, serves neither.
    #[test]
    fn tiles_a_stored_payload_serves_both_formats_and_a_malformed_one_neither() {
        let (store, dir) = temp_store("formats");
        let conn = store.conn();
        let key = tile_key();
        let (z, x, y) = key;
        for version in [FORMAT_VERSION, FORMAT_VERSION_V2] {
            assert_eq!(
                stored(conn, key, &[], "", version).unwrap(),
                Some(empty_payload_version(version)),
                "no day touches it"
            );
        }
        put_day(conn, "2026-06-10", 50.0, 10.0, 5);
        warm_all(conn);
        let days = tiles::touching(conn, z, x, y).unwrap();
        let tag = validator(FORMAT_VERSION_V2, z, x, y, &days);
        for version in [FORMAT_VERSION, FORMAT_VERSION_V2] {
            let own = validator(version, z, x, y, &days);
            assert_eq!(stored_validator(&own, version, key, &days), tag);
            assert_eq!(stored(conn, key, &days, &tag, version).unwrap(), None);
        }
        let Built::Final(drawn) =
            payload_within(conn, key, &days, &tag, TileSegments::new()).unwrap()
        else {
            panic!("warm: final");
        };
        let v1 = v1_from_v2(&drawn).unwrap();
        assert_ne!(v1, empty_payload_version(FORMAT_VERSION));
        let read = |tag: &str| {
            [FORMAT_VERSION, FORMAT_VERSION_V2]
                .map(|version| stored(conn, key, &days, tag, version).unwrap())
        };
        assert_eq!(read(&tag), [Some(v1.clone()), Some(drawn.clone())]);
        assert_eq!(read("another"), [None, None]);
        let mut late = drawn.clone();
        late.pop();
        for broken in [Vec::new(), late, v1] {
            tiles::put(conn, z, x, y, &tag, &broken).unwrap();
            assert_eq!(read(&tag), [None, None]);
        }
        drop(store);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// A tile is drawn off the store lock, so a deletion can land before it is stored: it must not
    /// bring the deleted day back into the cache.
    #[test]
    fn tiles_a_tile_drawn_before_its_day_changed_is_not_stored() {
        let (store, dir) = temp_store("overtaken");
        let conn = store.conn();
        put_day(conn, "2026-06-10", 50.0, 10.0, 5);
        warm_all(conn);
        let (z, x, y) = tile_key();
        let days = tiles::touching(conn, z, x, y).unwrap();
        let tag = validator(FORMAT_VERSION_V2, z, x, y, &days);
        let Built::Final(drawn) = draw(conn, (z, x, y), &days, TileSegments::new()).unwrap() else {
            panic!("warm: final");
        };
        conn.execute(
            "DELETE FROM points WHERE ts_ms = (SELECT max(ts_ms) FROM points)",
            [],
        )
        .unwrap();
        keep_drawn(conn, (z, x, y), &tag, &drawn).unwrap();
        assert!(tiles::get(conn, z, x, y).unwrap().is_none());

        let days = tiles::touching(conn, z, x, y).unwrap();
        let tag = validator(FORMAT_VERSION_V2, z, x, y, &days);
        keep_drawn(conn, (z, x, y), &tag, &drawn).unwrap();
        assert!(tiles::get(conn, z, x, y).unwrap().is_some());
        drop(store);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// A map that moves on drops its tile requests, but a drawing that has begun goes on: it keeps
    /// its place until it ends, so dropped requests never add up to more drawings at once.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn tiles_a_dropped_request_keeps_its_place_until_its_drawing_ends() {
        use std::sync::{Arc, mpsc};
        let (store, dir) = temp_store("dropped");
        drop(store);
        let state = ApiState::with_clock(dir.join("hub.sqlite"), Arc::new(|| 0));
        // A drawing begins with a look at the store, so holding the store stops it there.
        let (held, holding) = mpsc::channel();
        let (release, released) = mpsc::channel::<()>();
        let holder = tokio::spawn({
            let state = state.clone();
            async move {
                state
                    .with_store(move |_| {
                        held.send(()).unwrap();
                        let _ = released.recv();
                        Ok(())
                    })
                    .await
            }
        });
        tokio::task::spawn_blocking(move || holding.recv().unwrap())
            .await
            .unwrap();
        for left in [1, 0] {
            let state = state.clone();
            let request =
                tokio::spawn(async move { draw_apart(&state, tile_key(), 2).await.map(|_| ()) });
            let begun = async {
                while DRAWING.available_permits() > left {
                    tokio::time::sleep(std::time::Duration::from_millis(5)).await;
                }
            };
            tokio::time::timeout(std::time::Duration::from_secs(10), begun)
                .await
                .expect("a dropped request gave its place back too early");
            request.abort();
            assert!(request.await.unwrap_err().is_cancelled());
        }
        assert_eq!(DRAWING.available_permits(), 0);
        release.send(()).unwrap();
        holder.await.unwrap().unwrap();
        let ended = tokio::time::timeout(std::time::Duration::from_secs(10), DRAWING.acquire());
        drop(ended.await.expect("the drawings ended").unwrap());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn tiles_a_cold_day_behind_the_draw_budget_makes_the_payload_partial() {
        // Review input (B3 medium 10): the draw budget ended the loop before a cold touching day
        // was looked at, so the payload came back final, stored and ETagged.
        let (store, dir) = temp_store("m10");
        let conn = store.conn();
        let days = ["2026-06-10", "2026-06-11", "2026-06-12"];
        for day in days {
            put_day(conn, day, 50.0, 10.0, 5);
        }
        warm_all(conn);
        let (z, x, y) = tile_key();
        let touching = tiles::touching(conn, z, x, y).unwrap();
        assert_eq!(touching.len(), 3);

        // All warm: final and stored, even when the budget ends the build early.
        let tag = validator(FORMAT_VERSION_V2, z, x, y, &touching);
        let built = payload_within(conn, (z, x, y), &touching, &tag, one_draw()).unwrap();
        assert!(matches!(built, Built::Final(_)));
        assert!(tiles::get(conn, z, x, y).unwrap().is_some());
        conn.execute("DELETE FROM tiles", []).unwrap();

        // The middle day is read last (spread order 0, 2, 1) and is cold.
        crate::store::geometry::clear_day(conn, days[1]).unwrap();
        let built = payload_within(conn, (z, x, y), &touching, &tag, one_draw()).unwrap();
        assert!(matches!(built, Built::Partial { .. }), "{built:?}");
        assert!(tiles::get(conn, z, x, y).unwrap().is_none(), "not stored");
        drop(store);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// Issue #128: browsing unchanged history kept every new tile key, empty ones too, so the
    /// cache and every snapshot grew with each pan. An empty tile is no longer stored and the
    /// cache stays within its budget, oldest out first; its totals follow every write.
    #[test]
    fn tiles_browsing_keeps_the_cache_within_its_budget() {
        let (store, dir) = temp_store("budget");
        let conn = store.conn();
        // One day of 40 fixes going east from (50, 10), about 2.8 km.
        put_day(conn, "2026-06-10", 50.0, 10.0, 40);
        warm_all(conn);
        let (nx, ny) = normalised(50.0, 10.0).unwrap();
        let (cx, cy) = ((nx * 65_536.0) as u32, (ny * 65_536.0) as u32);
        // Browse a 9 x 9 block of z16 tiles round the start of the track: the day's box reaches
        // all of them, the track only a row of them.
        let mut drawn = 0;
        for dy in 0..9u32 {
            for dx in 0..9u32 {
                let (x, y) = (cx - 4 + dx, cy - 4 + dy);
                let days = tiles::touching(conn, 16, x, y).unwrap();
                assert_eq!(days.len(), 1);
                let tag = validator(FORMAT_VERSION_V2, 16, x, y, &days);
                let Built::Final(body) =
                    payload_within(conn, (16, x, y), &days, &tag, TileSegments::new()).unwrap()
                else {
                    panic!("warm");
                };
                drawn += usize::from(body.len() > 8);
            }
        }
        let stored = tiles::cache_size(conn).unwrap();
        println!("81 tiles browsed, {drawn} drawn, stored {stored:?}");
        assert!(drawn > 0 && drawn < 81);
        assert_eq!(stored.0, drawn as i64, "only tiles with segments are kept");

        // A budget of three tiles: the cache never holds more, the newest stay.
        let budget = tiles::Budget {
            rows: 3,
            bytes: i64::MAX,
        };
        let total = |c: &Connection| -> (i64, i64) {
            c.query_row(
                "SELECT count(*), coalesce(sum(length(payload)), 0) FROM tiles",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap()
        };
        for i in 0..10u32 {
            tiles::put_within(conn, (16, i, 0), "\"t\"", &[1u8; 20], budget).unwrap();
            assert!(tiles::cache_size(conn).unwrap().0 <= 3);
        }
        assert_eq!(tiles::cache_size(conn).unwrap(), total(conn));
        let kept: Vec<u32> = conn
            .prepare("SELECT x FROM tiles ORDER BY x")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect();
        assert_eq!(kept, [7, 8, 9]);
        // Putting a held key again makes it the newest; a byte budget holds too.
        tiles::put_within(conn, (16, 7, 0), "\"t\"", &[1u8; 30], budget).unwrap();
        let bytes = tiles::Budget {
            rows: i64::MAX,
            bytes: 50,
        };
        tiles::put_within(conn, (16, 11, 0), "\"t\"", &[1u8; 20], bytes).unwrap();
        assert_eq!(total(conn), (2, 50));
        assert!(tiles::get(conn, 16, 7, 0).unwrap().is_some());
        assert!(tiles::get(conn, 16, 9, 0).unwrap().is_none());
        // Deleting the day forgets its tiles and the totals follow.
        crate::store::geometry::clear_day(conn, "2026-06-10").unwrap();
        conn.execute("DELETE FROM tiles", []).unwrap();
        assert_eq!(tiles::cache_size(conn).unwrap(), (0, 0));
        drop(store);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// VM steps the statement `sql` takes.
    fn steps(conn: &Connection, sql: &str) -> i32 {
        let mut stmt = conn.prepare(sql).unwrap();
        let mut rows = stmt.query([]).unwrap();
        while rows.next().unwrap().is_some() {}
        drop(rows);
        stmt.get_status(StatementStatus::VmStep)
    }

    #[test]
    fn tiles_summary_validator_and_bounds_cost_the_same_at_any_history_size() {
        // Review input (B5): the summary scanned every R*Tree row, even for a 304.
        let (store, dir) = temp_store("b5-cost");
        let conn = store.conn();
        put_day(conn, "2026-06-10", 50.0, 10.0, 5);
        let small = (
            steps(conn, SUMMARY_STATE_SQL),
            steps(conn, tiles::ROOT_NODE_SQL),
            steps(conn, "SELECT min(min_lon) FROM day_bounds"),
        );
        // One day in 20 000 boxes (a 1/8-degree grid of points), more than a depth-1 tree holds.
        let tx = conn.unchecked_transaction().unwrap();
        for i in 0..20_000i64 {
            let (lat, lon) = (
                -60.0 + (i / 200) as f64 * 0.125,
                -80.0 + (i % 200) as f64 * 0.125,
            );
            tx.execute(
                "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon,
                 horizontal_accuracy, speed, course, source, synthetic, break_before, keep)
                 VALUES ('d', ?1, 0, '2026-06-11', ?2, ?3, 5.0, 5.0, -1.0, 'phone', 0, 0, 0)",
                params![1_781_000_000_000i64 + i, lat + 0.01, lon + 0.01],
            )
            .unwrap();
        }
        tx.commit().unwrap();
        let big = (
            steps(conn, SUMMARY_STATE_SQL),
            steps(conn, tiles::ROOT_NODE_SQL),
            steps(conn, "SELECT min(min_lon) FROM day_bounds"),
        );
        assert_eq!(small.0, big.0, "the validator reads one row");
        assert_eq!(small.1, big.1, "the root node is one row at any size");
        assert!(big.2 > 100 * small.2, "the scan grows: {small:?} {big:?}");
        let depth: i64 = conn
            .query_row(
                "SELECT data FROM day_bounds_node WHERE nodeno = 1",
                [],
                |r| {
                    r.get::<_, Vec<u8>>(0)
                        .map(|d| i64::from(u16::from_be_bytes([d[0], d[1]])))
                },
            )
            .unwrap();
        assert!(depth >= 2, "tree depth {depth}");
        drop(store);
        let _ = std::fs::remove_dir_all(dir);
    }
}
