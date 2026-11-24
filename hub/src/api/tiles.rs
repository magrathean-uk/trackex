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

use axum::extract::rejection::PathRejection;
use axum::extract::{Path, State};
use axum::http::header::{CACHE_CONTROL, CONTENT_TYPE, ETAG};
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use rusqlite::Connection;

use super::history::etag_matches;
use super::{ApiError, ApiState, log_stderr};
use crate::auth::token;
use crate::geo::day::warm_lines;
use crate::geo::tiles::{
    FORMAT_VERSION, TileSegments, add_lines, empty_payload, encode, level_for_zoom,
};
use crate::store::tiles::{self, MAX_ZOOM, MIN_ZOOM};
use crate::store::{StoreError, geometry};

/// `GET /v1/tiles/{z}/{x}/{y}`.
pub async fn tile(
    State(state): State<ApiState>,
    path: Result<Path<(String, String, String)>, PathRejection>,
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
    let reply = state
        .with_store(move |store| {
            let conn = store.conn();
            let days = tiles::touching(conn, z, x, y)?;
            let tag = validator(z, x, y, &days);
            if etag_matches(&headers, &tag) {
                return Ok((tag, None));
            }
            let built = payload(conn, z, x, y, &days, &tag)?;
            Ok((tag, Some(built)))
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

/// The strong validator of tile `z/x/y` over the (day, generation) pairs that touch it.
fn validator(z: u8, x: u32, y: u32, days: &[(String, i64)]) -> String {
    let mut s = format!("tile|{FORMAT_VERSION}|{z}|{x}|{y}");
    for (day, generation) in days {
        s.push_str(&format!("|{day}:{generation}"));
    }
    format!("\"{}\"", &token::hex(&token::sha256(s.as_bytes()))[..32])
}

/// The payload of tile `z/x/y`: empty without a day, the stored one when its validator is `tag`,
/// otherwise drawn from the days' built geometry at the zoom's level, newest day first until the
/// tile is full. Never builds a day: a cold day is skipped and makes the payload partial. Only a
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
        return Ok(Built::Final(empty_payload()));
    }
    if let Some((stored, payload)) = tiles::get(conn, z, x, y)?
        && stored == tag
    {
        return Ok(Built::Final(payload));
    }
    let level = level_for_zoom(z);
    let mut segments = TileSegments::new();
    let mut cold = false;
    let mut unreadable = Vec::new();
    for (day, _) in days.iter().rev() {
        let Some(lines) = warm_lines(conn, day, level)? else {
            cold = true;
            if geometry::get(conn, day, level)?.is_some() {
                unreadable.push(day.clone());
            }
            continue;
        };
        if !add_lines(&mut segments, &lines, z, x, y) {
            break;
        }
    }
    let payload = encode(z, x, y, segments.into_weights());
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
    fn tiles_validator_follows_days_and_generations() {
        let a = validator(5, 1, 2, &[("2026-01-01".into(), 3)]);
        assert_eq!(a, validator(5, 1, 2, &[("2026-01-01".into(), 3)]));
        assert_ne!(a, validator(5, 1, 2, &[("2026-01-01".into(), 4)]));
        assert_ne!(a, validator(5, 1, 3, &[("2026-01-01".into(), 3)]));
        assert_ne!(a, validator(5, 1, 2, &[]));
        assert_eq!(a.len(), 34);
    }
}
