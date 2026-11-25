//! `GET /v1/tiles/{z}/{x}/{y}` (v1.1): one 512-pixel Web Mercator route tile of the all-time map,
//! built only from the cached per-day geometry (`day_geometry`), never from raw points, so the
//! phone's zone filtering, deletions and tombstone breaks hold exactly as in `GET /v1/tracks`.
//!
//! The strong `ETag` is a hash of the tile key, the payload format and every (day, generation)
//! with a box touching the tile, read from the `day_bounds` R*Tree and `day_index` alone (the
//! boxes, one per day and 1/8-degree cell of its points, are kept at write time, never taken on a
//! read): a 304, an empty tile and a current stored tile cost one indexed query and no build, and
//! a tile with no track near it finds no day. A tile with no day is the 8-byte empty payload and
//! is not stored. A build reads the touching days newest first and stops at the segment cap,
//! repeats included.
//!
//! A read never builds day geometry: the background warmer (`api::warm`) keeps it built after
//! every ingest, deletion and migration. When a day the build reaches is still cold, the reply
//! carries the warm days only, without an `ETag` and with `Cache-Control: no-store`, so no client
//! or cache keeps it as final; it is not stored, and the warmer is nudged.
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

use super::history::etag_matches;
use super::{ApiError, ApiState, log_stderr};
use crate::auth::token;
use crate::geo::day::warm_lines_in_tile;
use crate::geo::json_number;
use crate::geo::tiles::{
    FORMAT_VERSION, FORMAT_VERSION_V2, TileSegments, add_lines, decode_v2, empty_payload_version,
    encode_v2, level_for_zoom, spread_order, v1_from_v2,
};
use crate::store::tiles::{self, MAX_ZOOM, MIN_ZOOM};
use crate::store::{StoreError, geometry};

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
    let reply = state
        .with_store(move |store| {
            let conn = store.conn();
            let days = tiles::touching(conn, z, x, y)?;
            let tag = validator(version, z, x, y, &days);
            if etag_matches(&headers, &tag) {
                return Ok((tag, None));
            }
            let stored_tag = validator(FORMAT_VERSION_V2, z, x, y, &days);
            let built = payload(conn, z, x, y, &days, &stored_tag)?;
            Ok((tag, Some(built.into_version(version))))
        })
        .await;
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
            state.nudge_warmer(unreadable);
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

/// `GET /v1/tiles/summary` (additive): what a client drawing from tiles needs instead of the
/// whole-history tracks read, as a small JSON object with a strong `ETag` (304 on a match):
/// `revision`, a hash of the builder revision and every day's generation, which moves whenever any
/// tile validator can move (a client revalidates its tiles only when it changed); `days`, the days
/// with points, ascending, less any whose level-3 geometry is built and empty (the day list a
/// `tracks` reply would give); `vertices`, the level-3 vertices of the built days (a cold day
/// counts none until the warmer builds it); and `bounds`, `{west, south, east, north}` in degrees
/// around every day's point boxes (`day_bounds`, so up to about 0.6 degrees wider than the
/// points), or null with no points. Read from indexes alone: no geometry is built or read.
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
        .with_store(move |store| summary_body(store.conn()))
        .await;
    super::history::respond(reply, &headers)
}

/// The `GET /v1/tiles/summary` body.
fn summary_body(conn: &Connection) -> Result<String, StoreError> {
    let mut days = Vec::new();
    let mut vertices = 0u64;
    let mut revision = format!("summary|r{BUILD_REVISION}");
    let mut stmt = conn.prepare_cached(
        "SELECT d.day, d.generation, g.vertex_count FROM day_index d
         LEFT JOIN day_geometry g ON g.day = d.day AND g.level = 3
         WHERE d.point_count > 0 ORDER BY d.day",
    )?;
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        let day: String = row.get(0)?;
        let generation: i64 = row.get(1)?;
        let count: Option<i64> = row.get(2)?;
        revision.push_str(&format!("|{day}:{generation}"));
        if count == Some(0) {
            continue;
        }
        vertices += u64::try_from(count.unwrap_or(0)).unwrap_or(0);
        days.push(day);
    }
    let bounds: Option<(f64, f64, f64, f64)> = conn
        .prepare_cached(
            "SELECT min(min_lon), min(min_lat), max(max_lon), max(max_lat) FROM day_bounds",
        )?
        .query_row([], |r| {
            Ok(match (r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?) {
                (Some(w), Some(s), Some(e), Some(n)) => Some((w, s, e, n)),
                _ => None,
            })
        })?;
    let revision = &token::hex(&token::sha256(revision.as_bytes()))[..32];
    let mut s = format!(r#"{{"revision":"{revision}","days":["#);
    for (i, day) in days.iter().enumerate() {
        if i > 0 {
            s.push(',');
        }
        s.push('"');
        s.push_str(day);
        s.push('"');
    }
    s.push_str(&format!(r#"],"vertices":{vertices},"bounds":"#));
    match bounds {
        Some((w, south, e, n)) => {
            let lat = |v: f64| v.clamp(-90.0, 90.0);
            let lon = |v: f64| v.clamp(-180.0, 180.0);
            s.push_str(&format!(
                r#"{{"west":{},"south":{},"east":{},"north":{}}}"#,
                json_number(lon(w)),
                json_number(lat(south)),
                json_number(lon(e)),
                json_number(lat(n)),
            ));
        }
        None => s.push_str("null"),
    }
    s.push('}');
    Ok(s)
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
/// change (here the v2 speed bin and weight bytes, spread day order, thinning by weight and the
/// 16 384-segment cap) makes every stored tile and every phone's cached tag stale at once.
pub(crate) const BUILD_REVISION: u32 = 3;

/// The strong validator of tile `z/x/y` in payload format `version` over the (day, generation)
/// pairs that touch it.
fn validator(version: u32, z: u8, x: u32, y: u32, days: &[(String, i64)]) -> String {
    let mut s = format!("tile|{version}|r{BUILD_REVISION}|{z}|{x}|{y}");
    for (day, generation) in days {
        s.push_str(&format!("|{day}:{generation}"));
    }
    format!("\"{}\"", &token::hex(&token::sha256(s.as_bytes()))[..32])
}

/// The payload v2 of tile `z/x/y`: empty without a day, the stored one when its validator is `tag`,
/// otherwise drawn from the days' built geometry at the zoom's level, the days in `spread_order`
/// (newest first, then spread over every age) until the work budget, thinned by weight. Never builds a day: a cold day is skipped and makes the payload partial. Only a
/// final payload is stored; a failed store is logged and the next read draws the tile again.
fn payload(
    conn: &Connection,
    z: u8,
    x: u32,
    y: u32,
    days: &[(String, i64)],
    tag: &str,
) -> Result<Built, StoreError> {
    if days.is_empty() {
        return Ok(Built::Final(empty_payload_version(FORMAT_VERSION_V2)));
    }
    // A stored row that is not a well-formed payload v2 is built again.
    if let Some((stored, payload)) = tiles::get(conn, z, x, y)?
        && stored == tag
        && decode_v2(&payload).is_some()
    {
        return Ok(Built::Final(payload));
    }
    let level = level_for_zoom(z);
    let mut segments = TileSegments::new();
    let mut cold = false;
    let mut unreadable = Vec::new();
    for offset in spread_order(days.len()) {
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
    let payload = encode_v2(z, x, y, &segments);
    if cold {
        return Ok(Built::Partial {
            body: payload,
            unreadable,
        });
    }
    if let Err(e) = tiles::put(conn, z, x, y, tag, &payload) {
        log_stderr(&format!("trackex-hub: tile cache write failed: {e}"));
    }
    Ok(Built::Final(payload))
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
}
