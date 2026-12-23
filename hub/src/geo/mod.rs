//! Interface 3 geometry (`docs/api/hub-v1.md`): displayed points, route segments, simplification,
//! day summaries, the per-day geometry cache and the `visits` index of interface 4.

pub mod day;
pub mod gaps;
pub mod segments;
pub mod simplify;
pub mod tiles;
pub mod visits;

use crate::store::points::Source;

/// Earth radius for haversine and the local projection, metres.
pub const EARTH_RADIUS_M: f64 = 6_371_008.8;
/// Simplification tolerance of levels 0 to 3, metres.
pub const TOLERANCES_M: [f64; 4] = [2.0, 8.0, 25.0, 60.0];
/// `KEEP_MARGIN_M`: the level 3 tolerance.
pub const KEEP_MARGIN_M: f64 = TOLERANCES_M[3];
/// Consecutive points further apart than this end a segment, milliseconds.
pub const SEGMENT_GAP_MS: i64 = 600_000;
/// A higher-priority point within this time hides a point, milliseconds.
pub const OVERLAP_GAP_MS: i64 = 120_000;
/// Longest simplified chord, metres: a tile draws no segment of 5 km or more (`geo::tiles`), so
/// a chord replacing a continuous run of shorter edges stays well under that and the route keeps
/// drawing; a single raw edge that long is a genuine gap and stays undrawn.
pub const MAX_CHORD_M: f64 = 4_000.0;
/// Largest radius of a zone or deleted circle, metres.
pub const MAX_CIRCLE_RADIUS_M: f64 = 5000.0;
/// `VISIT_RADIUS_M` for the `visits` count per line.
pub const VISIT_RADIUS_M: f64 = 50.0;

/// The earliest local day the contract names. The phone's calendar has no year 0 and refuses a tile
/// summary or a tile that lists one, so ingest refuses such a time ([`is_before_first_date`]) and
/// the tile replies leave out a day an older hub stored.
pub const FIRST_DATE: &str = "0001-01-01";
/// [`FIRST_DATE`] at midnight, in milliseconds from 1970.
const FIRST_DATE_MS: i64 = -62_135_596_800_000;

/// Whether the UTC or the local date of an instant falls before [`FIRST_DATE`].
pub fn is_before_first_date(ts_ms: i64, utc_offset_min: i32) -> bool {
    ts_ms.min(ts_ms.saturating_add(i64::from(utc_offset_min) * 60_000)) < FIRST_DATE_MS
}

/// Display priority rank: phone, watch, health, files (gpx and timeline share a rank), overland.
pub fn rank(source: Source) -> u8 {
    use Source as S;
    match source {
        S::Phone => 0,
        S::Watch => 1,
        S::Health => 2,
        S::Gpx | S::Timeline => 3,
        S::Overland => 4,
    }
}

/// Haversine distance in metres.
pub fn haversine_m(lat1: f64, lon1: f64, lat2: f64, lon2: f64) -> f64 {
    let (p1, p2) = (lat1.to_radians(), lat2.to_radians());
    let dlat = p2 - p1;
    let dlon = (lon2 - lon1).to_radians();
    let h = (dlat / 2.0).sin().powi(2) + p1.cos() * p2.cos() * (dlon / 2.0).sin().powi(2);
    2.0 * EARTH_RADIUS_M * h.sqrt().min(1.0).asin()
}

/// `lon`, or the same meridian 360 degrees east or west, whichever lies within 180 degrees of
/// `reference`: longitude differences are taken the short way round, so a circle over the
/// antimeridian holds the fixes on both sides of it. Away from the antimeridian `lon` is returned
/// unchanged, so every other value is computed exactly as before.
pub fn unwrapped(lon: f64, reference: f64) -> f64 {
    let d = lon - reference;
    if d > 180.0 {
        lon - 360.0 * ((d + 180.0) / 360.0).floor()
    } else if d < -180.0 {
        lon + 360.0 * ((180.0 - d) / 360.0).floor()
    } else {
        lon
    }
}

/// Local equirectangular metres of `(lat, lon)` around `(lat0, lon0)`, longitude the short way.
pub fn project(lat0: f64, lon0: f64, lat: f64, lon: f64) -> (f64, f64) {
    plane(lat0, lon0, lat, unwrapped(lon, lon0))
}

/// [`project`] of a longitude already placed the way it should run (no unwrapping).
fn plane(lat0: f64, lon0: f64, lat: f64, lon: f64) -> (f64, f64) {
    let x = (lon - lon0).to_radians() * EARTH_RADIUS_M * lat0.to_radians().cos();
    let y = (lat - lat0).to_radians() * EARTH_RADIUS_M;
    (x, y)
}

/// Planar distance from `p` to the closed segment `a`-`b`.
pub fn point_segment_distance(p: (f64, f64), a: (f64, f64), b: (f64, f64)) -> f64 {
    let (dx, dy) = (b.0 - a.0, b.1 - a.1);
    let len2 = dx * dx + dy * dy;
    if len2 == 0.0 {
        return (p.0 - a.0).hypot(p.1 - a.1);
    }
    let t = (((p.0 - a.0) * dx + (p.1 - a.1) * dy) / len2).clamp(0.0, 1.0);
    (p.0 - (a.0 + t * dx)).hypot(p.1 - (a.1 + t * dy))
}

/// Gap between the edge `a`-`b` (lat, lon) and a circle: centre distance minus radius, metres;
/// negative when the edge enters the circle. Longitudes run the short way round.
pub fn edge_circle_gap(a: (f64, f64), b: (f64, f64), centre: (f64, f64), radius_m: f64) -> f64 {
    // `b` is placed the short way from `a`, so an edge across the antimeridian is as short as it
    // was walked; the pair then moves together by the shift that brings its midpoint within half a
    // world of the centre, so neither end decides the result and both orders measure alike.
    let b_short = unwrapped(b.1, a.1);
    let middle = (a.1 + b_short) / 2.0;
    let shift = unwrapped(middle, centre.1) - middle;
    let pa = plane(centre.0, centre.1, a.0, a.1 + shift);
    let pb = plane(centre.0, centre.1, b.0, b_short + shift);
    point_segment_distance((0.0, 0.0), pa, pb) - radius_m
}

/// `floor(x * 10^places + 0.5) / 10^places`.
pub fn round_half_up(x: f64, places: i32) -> f64 {
    let q = 10f64.powi(places);
    (x * q + 0.5).floor() / q
}

/// Formats a finite number in shortest round-trip decimal form. Non-finite values become `null`.
pub fn json_number(x: f64) -> String {
    if x.is_finite() {
        format!("{x}")
    } else {
        "null".to_owned()
    }
}

/// `YYYY-MM-DDTHH:MM:SS[.mmm]Z` for UTC milliseconds.
pub fn format_utc_ms(ts_ms: i64) -> String {
    let days = ts_ms.div_euclid(86_400_000);
    let ms_of_day = ts_ms.rem_euclid(86_400_000);
    let (y, m, d) = civil_from_days(days);
    let (h, rest) = (ms_of_day / 3_600_000, ms_of_day % 3_600_000);
    let (min, rest) = (rest / 60_000, rest % 60_000);
    let (s, ms) = (rest / 1000, rest % 1000);
    if ms == 0 {
        format!("{y:04}-{m:02}-{d:02}T{h:02}:{min:02}:{s:02}Z")
    } else {
        format!("{y:04}-{m:02}-{d:02}T{h:02}:{min:02}:{s:02}.{ms:03}Z")
    }
}

/// Day number from 1970-01-01 of a valid `YYYY-MM-DD`, or `None` when it is not a real date.
pub fn parse_date(s: &str) -> Option<i64> {
    let b = s.as_bytes();
    if b.len() != 10 || b[4] != b'-' || b[7] != b'-' {
        return None;
    }
    let digits = |r: std::ops::Range<usize>| -> Option<i64> {
        let part = &s[r];
        part.bytes()
            .all(|c| c.is_ascii_digit())
            .then(|| part.parse().ok())
            .flatten()
    };
    let (y, m, d) = (digits(0..4)?, digits(5..7)?, digits(8..10)?);
    if !(1..=12).contains(&m) || d < 1 || d > days_in_month(y, m) {
        return None;
    }
    Some(days_from_civil(y, m, d))
}

/// Whether `s` is `YYYY-MM` with a month from 01 to 12.
pub fn is_year_month(s: &str) -> bool {
    s.len() == 7 && parse_date(&format!("{s}-01")).is_some()
}

/// Whether `s` is four digits.
pub fn is_year(s: &str) -> bool {
    s.len() == 4 && s.bytes().all(|c| c.is_ascii_digit())
}

fn days_in_month(y: i64, m: i64) -> i64 {
    match m {
        2 if (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

/// Days from 1970-01-01 (Howard Hinnant's algorithm).
fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = y.div_euclid(400);
    let yoe = y.rem_euclid(400);
    let mp = (m + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// Proleptic Gregorian date of a day count from 1970-01-01.
fn civil_from_days(days: i64) -> (i64, i64, i64) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    (yoe + era * 400 + i64::from(m <= 2), m, d)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn history_dates_round_trip_and_reject_impossible_ones() {
        assert_eq!(parse_date("1970-01-01"), Some(0));
        assert_eq!(parse_date("2024-02-29"), Some(19_782));
        assert_eq!(parse_date("2023-02-29"), None);
        assert_eq!(parse_date("2026-13-01"), None);
        assert_eq!(parse_date("2026-6-14"), None);
        assert_eq!(parse_date("+026-06-14"), None);
        assert_eq!(format_utc_ms(1_781_420_400_000), "2026-06-14T07:00:00Z");
        assert_eq!(format_utc_ms(1_781_420_400_250), "2026-06-14T07:00:00.250Z");
        assert!(is_year_month("2026-06") && !is_year_month("2026-00"));
        assert!(is_year("2026") && !is_year("202x"));
    }

    #[test]
    fn a_time_is_before_the_first_date_in_utc_or_local_time() {
        assert_eq!(
            parse_date(FIRST_DATE).map(|d| d * 86_400_000),
            Some(FIRST_DATE_MS)
        );
        assert!(!is_before_first_date(FIRST_DATE_MS, 0));
        assert!(is_before_first_date(FIRST_DATE_MS - 1, 0));
        // 0001-01-01T00:30Z is still the year 0 an hour further west, and 0001-01-01T00:30 at
        // +01:00 is the year 0 in UTC.
        assert!(is_before_first_date(FIRST_DATE_MS + 1_800_000, -60));
        assert!(is_before_first_date(FIRST_DATE_MS - 1_800_000, 60));
        assert!(!is_before_first_date(FIRST_DATE_MS + 3_600_000, -60));
    }

    /// A circle over the antimeridian holds fixes on both sides of it, and an edge across it is
    /// the short one.
    #[test]
    fn history_circle_gaps_take_longitude_the_short_way() {
        let centre = (0.0, 179.9999);
        assert!(edge_circle_gap((0.0, -179.9999), (0.0, -179.9999), centre, 100.0) < 0.0);
        let gap = edge_circle_gap((0.0005, 179.999), (0.0005, -179.999), centre, 100.0);
        assert!((gap - (55.6 - 100.0)).abs() < 1.0, "{gap}");
        assert_eq!(unwrapped(10.0, 20.0), 10.0);
        assert_eq!(unwrapped(-179.0, 179.0), 181.0);
        assert_eq!(unwrapped(179.0, -179.0), -181.0);
        assert_eq!(unwrapped(540.0, 0.0), -180.0);
        // An edge across the meridian opposite the centre stays a short edge half a world away.
        let far = edge_circle_gap((0.0, 179.9995), (0.0, -179.9995), (0.0, 0.0), 1_000.0);
        assert!(far > 19_000_000.0, "{far}");
    }

    #[test]
    fn history_round_half_up_matches_the_contract() {
        assert_eq!(round_half_up(2.25, 1), 2.3);
        assert_eq!(round_half_up(0.125, 2), 0.13);
        assert_eq!(round_half_up(4215.36, 1), 4215.4);
        assert_eq!(json_number(10.0), "10");
        assert_eq!(json_number(0.0000001), "0.0000001");
    }
}
