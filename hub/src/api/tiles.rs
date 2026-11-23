//! `GET /v1/tiles/{z}/{x}/{y}` (v1.1): one 512-pixel Web Mercator route tile of the all-time map,
//! built only from the cached per-day geometry (`day_geometry`), never from raw points, so the
//! phone's zone filtering, deletions and tombstone breaks hold exactly as in `GET /v1/tracks`.
//!
//! The strong `ETag` is a hash of the tile key, the payload format and every (day, generation)
//! whose bounds touch the tile, read from `day_bounds` and `day_index` alone: a 304 and a current
//! stored tile cost two small queries and no build. A tile with no day is the 8-byte empty payload
//! and is not stored.

use axum::extract::rejection::PathRejection;
use axum::extract::{Path, State};
use axum::http::header::{CONTENT_TYPE, ETAG};
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use rusqlite::Connection;

use super::history::etag_matches;
use super::{ApiError, ApiState, log_stderr};
use crate::auth::token;
use crate::geo::day::{cached_lines, rebuild_day};
use crate::geo::tiles::{
    FORMAT_VERSION, SegmentWeights, add_lines, bounds_of, empty_payload, encode, level_for_zoom,
};
use crate::store::StoreError;
use crate::store::tiles::{self, MAX_ZOOM, MIN_ZOOM};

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
            refresh_bounds(conn)?;
            let days = tiles::touching(conn, z, x, y)?;
            let tag = validator(z, x, y, &days);
            if etag_matches(&headers, &tag) {
                return Ok((tag, None));
            }
            let payload = payload(conn, z, x, y, &days, &tag)?;
            Ok((tag, Some(payload)))
        })
        .await;
    let (tag, payload) = match reply {
        Ok(r) => r,
        Err(e) => return e.into_response(),
    };
    let etag = HeaderValue::from_str(&tag).expect("hex tag is a valid header value");
    match payload {
        None => (StatusCode::NOT_MODIFIED, [(ETAG, etag)]).into_response(),
        Some(body) => (
            StatusCode::OK,
            [
                (
                    CONTENT_TYPE,
                    HeaderValue::from_static("application/octet-stream"),
                ),
                (ETAG, etag),
            ],
            body,
        )
            .into_response(),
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

/// The strong validator of tile `z/x/y` over the (day, generation) pairs that touch it.
fn validator(z: u8, x: u32, y: u32, days: &[(String, i64)]) -> String {
    let mut s = format!("tile|{FORMAT_VERSION}|{z}|{x}|{y}");
    for (day, generation) in days {
        s.push_str(&format!("|{day}:{generation}"));
    }
    format!("\"{}\"", &token::hex(&token::sha256(s.as_bytes()))[..32])
}

/// Takes the bounds of every day whose bounds are missing or older than its generation, from its
/// cached geometry (rebuilt first when its points changed without its cache being cleared), in one
/// transaction. After an ingest that is one day; after the migration it is every day, once.
pub fn refresh_bounds(conn: &Connection) -> Result<(), StoreError> {
    let stale = tiles::stale_days(conn)?;
    if stale.is_empty() {
        return Ok(());
    }
    let tx = conn.unchecked_transaction()?;
    for (day, generation, had_row) in &stale {
        if *had_row {
            // The points moved on without the cache being cleared: rebuilding clears it (and the
            // tiles of the old bounds) and draws the day again.
            rebuild_day(&tx, day)?;
        }
        let mut levels = Vec::with_capacity(4);
        for level in 0..4u8 {
            levels.push(cached_lines(&tx, day, level)?.0);
        }
        let bounds = bounds_of(levels.iter().map(Vec::as_slice));
        tiles::put_bounds(&tx, day, *generation, bounds)?;
    }
    tx.commit()?;
    Ok(())
}

/// The payload of tile `z/x/y`: empty without a day, the stored one when its validator is `tag`,
/// otherwise built from the days' cached geometry at the zoom's level and stored. A failed store
/// is logged; the next read builds the tile again.
fn payload(
    conn: &Connection,
    z: u8,
    x: u32,
    y: u32,
    days: &[(String, i64)],
    tag: &str,
) -> Result<Vec<u8>, StoreError> {
    if days.is_empty() {
        return Ok(empty_payload());
    }
    if let Some((stored, payload)) = tiles::get(conn, z, x, y)?
        && stored == tag
    {
        return Ok(payload);
    }
    let level = level_for_zoom(z);
    let mut weights = SegmentWeights::new();
    for (day, _) in days {
        let (lines, _) = cached_lines(conn, day, level)?;
        add_lines(&mut weights, &lines, z, x, y);
    }
    let payload = encode(z, x, y, weights);
    if let Err(e) = tiles::put(conn, z, x, y, tag, &payload) {
        log_stderr(&format!("trackex-hub: tile cache write failed: {e}"));
    }
    Ok(payload)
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
