//! Proleptic Gregorian date arithmetic (Howard Hinnant's algorithms), shared by ingestion, geometry and storage so
//! that all three put an instant on the same day. Nothing is validated here: callers check their own years,
//! offsets and formats.

/// Days in `month` (1 to 12) of `year`.
pub(crate) fn days_in_month(year: i64, month: i64) -> i64 {
    match month {
        2 if (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

/// Days from 1970-01-01 to a date.
pub(crate) fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y.rem_euclid(400);
    let mp = (month + 9) % 12;
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// The (year, month, day) of a day count from 1970-01-01.
pub(crate) fn civil_from_days(days: i64) -> (i64, i64, i64) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    (yoe + era * 400 + i64::from(month <= 2), month, day)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::ingest::parse_timestamp;
    use crate::geo::{format_utc_ms, parse_date};
    use crate::store::points::day_key;

    /// Every date of a full cycle of 400 years, counted on from its first one, with the epoch and the century years
    /// inside it. The count is by month lengths alone, so neither direction is only checked against the other.
    #[test]
    fn every_date_of_a_gregorian_cycle_converts_both_ways() {
        let mut days = days_from_civil(1700, 1, 1);
        assert_eq!(days, -98_615);
        for year in 1700..2100 {
            for month in 1..=12 {
                for day in 1..=days_in_month(year, month) {
                    assert_eq!(days_from_civil(year, month, day), days);
                    assert_eq!(civil_from_days(days), (year, month, day));
                    days += 1;
                }
            }
        }
        assert_eq!(days, -98_615 + 146_097);
        assert_eq!(
            [1700, 1800, 1900, 2000, 2024, 2026].map(|y| days_in_month(y, 2)),
            [28, 28, 28, 29, 29, 28]
        );
        assert_eq!(civil_from_days(0), (1970, 1, 1));
        assert_eq!(civil_from_days(-1), (1969, 12, 31));
    }

    /// What ingestion reads, storage keys and geometry writes and reads back name one day, at both offset limits.
    #[test]
    fn ingestion_storage_and_geometry_agree_on_the_day() {
        for date in [
            "0001-01-02",
            "1899-12-31",
            "1900-02-28",
            "1900-03-01",
            "1969-12-31",
            "1970-01-01",
            "2000-02-29",
            "2024-02-29",
            "2100-02-28",
            "9999-12-30",
        ] {
            for (offset, minutes) in [("-14:00", -840), ("Z", 0), ("+14:00", 840)] {
                for time in ["00:00:00", "23:59:59.999"] {
                    let text = format!("{date}T{time}{offset}");
                    let (ts_ms, offset_min) = parse_timestamp(&text).unwrap();
                    assert_eq!(offset_min, minutes);
                    assert_eq!(day_key(ts_ms, offset_min), date, "{text}");
                    let utc = format_utc_ms(ts_ms);
                    assert_eq!(parse_timestamp(&utc), Ok((ts_ms, 0)), "{text}");
                    assert_eq!(
                        parse_date(&utc[..10]),
                        Some(ts_ms.div_euclid(86_400_000)),
                        "{text}"
                    );
                }
            }
        }
        for date in [
            "1900-02-29",
            "2100-02-29",
            "2026-02-29",
            "2026-04-31",
            "2026-13-01",
        ] {
            assert_eq!(parse_date(date), None, "{date}");
            assert!(
                parse_timestamp(&format!("{date}T00:00:00Z")).is_err(),
                "{date}"
            );
        }
    }
}
