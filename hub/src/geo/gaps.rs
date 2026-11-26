//! Breaks across deleted gaps (DEC-060 as amended): two consecutive points of one source are not
//! joined when a tombstoned key of that source lies strictly between their timestamps. The break
//! is derived whenever geometry is drawn, not stored at ingest, so it does not depend on the order
//! in which points arrive.

use rusqlite::{Connection, params};

use crate::store::StoreError;
use crate::store::points::{NewPoint, Source};

/// Tombstoned keys per source within the time ranges they were loaded for, ascending.
#[derive(Debug, Default)]
pub struct DeletedGaps {
    keys: Vec<(Source, Vec<i64>)>,
}

impl DeletedGaps {
    /// The tombstoned keys between the first and last point of each source in `points` (one
    /// index-backed query per source present).
    pub fn for_points(conn: &Connection, points: &[NewPoint]) -> Result<Self, StoreError> {
        let mut ranges: Vec<(Source, i64, i64)> = Vec::new();
        for p in points {
            match ranges.iter_mut().find(|r| r.0 == p.source) {
                Some(r) => {
                    r.1 = r.1.min(p.ts_ms);
                    r.2 = r.2.max(p.ts_ms);
                }
                None => ranges.push((p.source, p.ts_ms, p.ts_ms)),
            }
        }
        Self::in_ranges(conn, &ranges)
    }

    /// The tombstoned keys of each `(source, from, to)` strictly inside `from..to`.
    pub fn in_ranges(conn: &Connection, ranges: &[(Source, i64, i64)]) -> Result<Self, StoreError> {
        let mut stmt = conn.prepare_cached(
            "SELECT ts_ms FROM deleted_keys WHERE source = ?1 AND ts_ms > ?2 AND ts_ms < ?3
             ORDER BY ts_ms",
        )?;
        let mut keys = Vec::new();
        for &(source, from, to) in ranges {
            if to - from < 2 {
                continue;
            }
            let times = stmt
                .query_map(params![source.as_str(), from, to], |r| r.get(0))?
                .collect::<Result<Vec<i64>, _>>()?;
            if !times.is_empty() {
                keys.push((source, times));
            }
        }
        Ok(Self { keys })
    }

    /// Gaps from explicit `(source, ascending keys)`.
    pub fn from_keys(keys: Vec<(Source, Vec<i64>)>) -> Self {
        Self { keys }
    }

    /// Whether a tombstoned key of `source` lies strictly between `after` and `before`.
    pub fn between(&self, source: Source, after: i64, before: i64) -> bool {
        self.keys
            .iter()
            .find(|(s, _)| *s == source)
            .is_some_and(|(_, times)| {
                let i = times.partition_point(|&t| t <= after);
                times.get(i).is_some_and(|&t| t < before)
            })
    }
}
