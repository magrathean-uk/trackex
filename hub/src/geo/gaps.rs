//! Breaks across deleted gaps (DEC-060 as amended): two consecutive points of one source are not
//! joined when a tombstoned key of that source lies strictly between their timestamps. The break
//! is derived whenever geometry is drawn, not stored at ingest, so it does not depend on the order
//! in which points arrive.
//!
//! Purged runs (issue #270): an area purge records the time span of each run of points it removed,
//! never the circle. A run is contiguous within one source: it ends at the first kept point of that
//! source, and two removed points more than `SEGMENT_GAP_MS` apart never share one. The hub has
//! one owner whose phone and Watch travel together, so the time window is the private thing: two
//! points of the run's install are not joined when their times touch or span the run, and two
//! points of another install are not joined when their edge holds a boundary of the run (it starts
//! before the run or ends after it), whenever they arrived, so a late fix outside the cleared
//! circle is never drawn across it. Another install's edge that lies inside the run stays, so an
//! hours-long run does not erase a Watch route recorded elsewhere in that window.

use rusqlite::{Connection, params};

use crate::store::StoreError;
use crate::store::points::{NewPoint, Source};

/// Tombstoned keys per source within the time ranges they were loaded for, ascending.
#[derive(Debug, Default)]
pub struct DeletedGaps {
    keys: Vec<(Source, Vec<i64>)>,
    /// Purged runs overlapping the loaded points, `(install, from, to, greatest to so far)` in
    /// UTC ms, ascending by `from`.
    purged: Vec<(String, i64, i64, i64)>,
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
        let gaps = Self::in_ranges(conn, &ranges)?;
        match ranges.iter().fold(None, |acc: Option<(i64, i64)>, r| {
            Some(acc.map_or((r.1, r.2), |(lo, hi)| (lo.min(r.1), hi.max(r.2))))
        }) {
            Some((from, to)) => gaps.with_purged(conn, from, to),
            None => Ok(gaps),
        }
    }

    /// These gaps with every purged run of any install that touches `from..=to` (UTC ms).
    pub fn with_purged(
        mut self,
        conn: &Connection,
        from: i64,
        to: i64,
    ) -> Result<Self, StoreError> {
        let mut stmt = conn.prepare_cached(
            "SELECT device_id, from_ms, to_ms FROM purged_run WHERE from_ms <= ?2 AND to_ms >= ?1
             ORDER BY from_ms, to_ms",
        )?;
        let runs = stmt
            .query_map(params![from, to], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
            .collect::<Result<Vec<(String, i64, i64)>, _>>()?;
        let mut reach = i64::MIN;
        self.purged = runs
            .into_iter()
            .map(|(device, from, to)| {
                reach = reach.max(to);
                (device, from, to, reach)
            })
            .collect();
        Ok(self)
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

    /// Whether a purged run breaks the edge from `a` to `b` (see [`Self::purged_within`]).
    pub fn purged_between(&self, a: &NewPoint, b: &NewPoint) -> bool {
        self.purged_within(
            [&a.device_id, &b.device_id],
            a.ts_ms.min(b.ts_ms),
            a.ts_ms.max(b.ts_ms),
        )
    }

    /// Whether a purged run breaks an edge over `lo..=hi` (UTC ms) between points of `installs`:
    /// a run of one of those installs that the edge touches, or a run of any other install of
    /// which the edge holds a boundary (`lo` before its start or `hi` after its end).
    pub fn purged_within(&self, installs: [&str; 2], lo: i64, hi: i64) -> bool {
        let mut i = self.purged.partition_point(|r| r.1 <= hi);
        while i > 0 {
            i -= 1;
            let (device, from, to, reach) = &self.purged[i];
            if *reach < lo {
                return false;
            }
            if *to >= lo && (installs.contains(&device.as_str()) || lo < *from || hi > *to) {
                return true;
            }
        }
        false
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
