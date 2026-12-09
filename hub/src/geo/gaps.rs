//! Breaks across deleted gaps (DEC-060 as amended): two consecutive points of one source are not
//! joined when a tombstoned key of that source lies strictly between their timestamps. The break
//! is derived whenever geometry is drawn, not stored at ingest, so it does not depend on the order
//! in which points arrive.
//!
//! Purged runs (issue #270): an area purge records, per install, the time span of each run of
//! points it removed, never the circle. Two points of one install are not joined when their times
//! touch or span such a run, whatever their source and whenever they arrived, so a late fix outside
//! the cleared circle is never drawn across it.

use rusqlite::{Connection, params};

use crate::store::StoreError;
use crate::store::points::{NewPoint, Source};

/// Tombstoned keys per source within the time ranges they were loaded for, ascending.
#[derive(Debug, Default)]
pub struct DeletedGaps {
    keys: Vec<(Source, Vec<i64>)>,
    /// Purged runs per install, `(from, to)` in UTC ms, ascending by `from`.
    purged: Vec<(String, Vec<(i64, i64)>)>,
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
        let mut gaps = Self::in_ranges(conn, &ranges)?;
        let mut installs: Vec<(&str, i64, i64)> = Vec::new();
        for p in points {
            match installs.iter_mut().find(|r| r.0 == p.device_id) {
                Some(r) => {
                    r.1 = r.1.min(p.ts_ms);
                    r.2 = r.2.max(p.ts_ms);
                }
                None => installs.push((&p.device_id, p.ts_ms, p.ts_ms)),
            }
        }
        let mut stmt = conn.prepare_cached(
            "SELECT from_ms, to_ms FROM purged_run
             WHERE device_id = ?1 AND from_ms <= ?3 AND to_ms >= ?2 ORDER BY from_ms",
        )?;
        for (device, from, to) in installs {
            let runs = stmt
                .query_map(params![device, from, to], |r| Ok((r.get(0)?, r.get(1)?)))?
                .collect::<Result<Vec<(i64, i64)>, _>>()?;
            if !runs.is_empty() {
                gaps.purged.push((device.to_owned(), runs));
            }
        }
        Ok(gaps)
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
        Ok(Self {
            keys,
            purged: Vec::new(),
        })
    }

    /// Gaps from explicit `(source, ascending keys)`.
    pub fn from_keys(keys: Vec<(Source, Vec<i64>)>) -> Self {
        Self {
            keys,
            purged: Vec::new(),
        }
    }

    /// Whether the edge from `a` to `b` touches or spans a purged run of either end's install.
    pub fn purged_between(&self, a: &NewPoint, b: &NewPoint) -> bool {
        let (lo, hi) = (a.ts_ms.min(b.ts_ms), a.ts_ms.max(b.ts_ms));
        self.purged
            .iter()
            .filter(|(device, _)| *device == a.device_id || *device == b.device_id)
            .any(|(_, runs)| {
                runs.iter()
                    .take_while(|&&(from, _)| from <= hi)
                    .any(|&(_, to)| to >= lo)
            })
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
