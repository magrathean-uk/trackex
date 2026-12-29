//! New points need a UTC date and a local date in years 0001 to 9999; deletion keys may still name
//! year 0000. The fixtures are the ones `tools/contract` and the phone's tests read.

use std::path::Path;

use hub::api::ingest::{parse_batch, parse_timestamp};
use hub::geo::{format_utc_ms, is_after_last_date, is_before_first_date};

/// 0001-01-01T00:00:00.000Z.
const FIRST_MS: i64 = -62_135_596_800_000;
/// 9999-12-31T23:59:59.999Z.
const LAST_MS: i64 = 253_402_300_799_999;

fn fixture(path: &str) -> Vec<u8> {
    std::fs::read(
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../fixtures")
            .join(path),
    )
    .unwrap()
}

fn outside(ts_ms: i64, offset_min: i32) -> bool {
    is_before_first_date(ts_ms, offset_min) || is_after_last_date(ts_ms, offset_min)
}

/// The offset may come apart from the timestamp, so both ends are judged on both clocks.
#[test]
fn an_offset_cannot_move_a_point_out_of_years_1_to_9999() {
    for (ts_ms, offset_min) in [
        (FIRST_MS, 0),
        (FIRST_MS, 840),
        (FIRST_MS + 840 * 60_000, -840),
        (LAST_MS, 0),
        (LAST_MS, -840),
        (LAST_MS - 840 * 60_000, 840),
    ] {
        assert!(!outside(ts_ms, offset_min), "{ts_ms} {offset_min}");
    }
    for (ts_ms, offset_min) in [
        (FIRST_MS - 1, 60),
        (FIRST_MS, -1),
        (LAST_MS + 1, -60),
        (LAST_MS, 1),
        (LAST_MS - 840 * 60_000 + 1, 840),
    ] {
        assert!(outside(ts_ms, offset_min), "{ts_ms} {offset_min}");
    }
}

#[test]
fn long_fractions_at_both_ends_are_truncated() {
    let points = parse_batch(&fixture(
        "overland/valid/overland-batch--timestamp-long-fraction.json",
    ))
    .unwrap();
    let utc: Vec<_> = points.iter().map(|p| format_utc_ms(p.ts_ms)).collect();
    assert_eq!(
        utc,
        [
            "0001-01-01T00:00:00Z",
            "0001-01-01T14:00:00.001Z",
            "2026-06-14T07:00:00.123Z",
            "9999-12-31T23:59:59.999Z",
            "9999-12-31T09:59:59.999Z",
        ]
    );
}

#[test]
fn both_invalid_ends_are_refused() {
    for name in ["local-year-10000", "utc-year-zero"] {
        let body = fixture(&format!("overland/invalid/overland-batch--{name}.json"));
        assert_eq!(parse_batch(&body).expect_err(name).code, "invalid_body");
    }
    for text in ["9999-12-31T10:00:00-14:00", "0001-01-01T13:59:59+14:00"] {
        let body = format!(
            r#"{{"locations":[{{"type":"Feature","geometry":{{"type":"Point","coordinates":[10,50]}},"properties":{{"timestamp":"{text}"}}}}]}}"#
        );
        assert_eq!(
            parse_batch(body.as_bytes()).expect_err(text).code,
            "invalid_body"
        );
    }
}

#[test]
fn offsets_reach_fourteen_hours_either_way_and_no_further() {
    let points = parse_batch(&fixture(
        "overland/valid/overland-batch--accepted-offsets.json",
    ))
    .unwrap();
    let read: Vec<_> = points
        .iter()
        .map(|p| (format_utc_ms(p.ts_ms), p.utc_offset_min))
        .collect();
    assert_eq!(
        read,
        [
            ("2026-06-14T07:00:00Z".to_owned(), 840),
            ("2026-06-14T07:00:01Z".to_owned(), -840),
            ("2026-06-14T07:00:02Z".to_owned(), 60),
            ("2026-06-14T07:00:03.999Z".to_owned(), -150),
        ]
    );
    let late = fixture("overland/invalid/overland-batch--late-offset.json");
    assert_eq!(parse_batch(&late).unwrap_err().code, "invalid_body");
}

/// The timestamps of a `delete-keys` fixture.
fn keys(path: &str) -> Vec<String> {
    #[derive(serde::Deserialize)]
    struct Body {
        timestamps: Vec<String>,
    }
    axum::Json::<Body>::from_bytes(&fixture(path))
        .unwrap()
        .0
        .timestamps
}

#[test]
fn a_deletion_key_may_still_name_year_zero() {
    for text in keys("hub/valid/delete-keys--year-zero.json") {
        let (ts_ms, _) = parse_timestamp(&text).unwrap();
        assert!(ts_ms < FIRST_MS);
        assert_eq!(format_utc_ms(ts_ms), text);
    }
    for text in keys("hub/invalid/delete-keys--year-zero-bad-date.json") {
        assert!(parse_timestamp(&text).is_err(), "{text}");
    }
}
