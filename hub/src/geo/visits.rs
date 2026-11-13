//! The interface 4 `visits` count: the number of distinct days with a displayed point within
//! `VISIT_RADIUS_M` of a line's first vertex and one within that radius of its last vertex.
//!
//! The index holds every displayed point in a grid of about 55 m cells and is rebuilt when the
//! stored points change ([`geometry::PointsFingerprint`]: inserts, deletions and changes of
//! time, position or source move it; flag updates do not change which points are displayed).

use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};

use rusqlite::Connection;

use crate::store::StoreError;
use crate::store::geometry;
use crate::store::points::NewPoint;

use super::segments::displayed;
use super::{EARTH_RADIUS_M, VISIT_RADIUS_M, haversine_m};

const CELL_DEG: f64 = 0.0005;

#[derive(Clone, Copy)]
struct Entry {
    lat: f64,
    lon: f64,
    day: u32,
}

/// Displayed points of every day in a lat/lon grid.
#[derive(Default)]
pub struct VisitIndex {
    cells: HashMap<(i32, i32), Vec<Entry>>,
}

fn cell(v: f64) -> i32 {
    (v / CELL_DEG).floor() as i32
}

impl VisitIndex {
    /// Builds the index from every stored point.
    pub fn build(conn: &Connection) -> Result<Self, StoreError> {
        let mut index = Self::default();
        let mut day_no = 0u32;
        let mut current: Option<String> = None;
        let mut points: Vec<NewPoint> = Vec::new();
        geometry::scan_points(conn, |day, p| {
            if current.as_deref() != Some(day) {
                index.add_day(&points, day_no);
                points.clear();
                day_no += 1;
                current = Some(day.to_owned());
            }
            points.push(p);
        })?;
        index.add_day(&points, day_no);
        Ok(index)
    }

    fn add_day(&mut self, points: &[NewPoint], day: u32) {
        for i in displayed(points) {
            let p = &points[i];
            self.cells
                .entry((cell(p.lat), cell(p.lon)))
                .or_default()
                .push(Entry {
                    lat: p.lat,
                    lon: p.lon,
                    day,
                });
        }
    }

    /// The sorted distinct days with a displayed point within `VISIT_RADIUS_M` of `(lat, lon)`.
    fn days_near(&self, lat: f64, lon: f64) -> Vec<u32> {
        let r_deg = (VISIT_RADIUS_M / EARTH_RADIUS_M).to_degrees() * 1.01;
        let (lat_lo, lat_hi) = (cell(lat - r_deg), cell(lat + r_deg));
        let cos = (lat.abs() + r_deg).min(90.0).to_radians().cos();
        let mut days = Vec::new();
        let mut take = |entries: &Vec<Entry>| {
            for e in entries {
                if haversine_m(lat, lon, e.lat, e.lon) <= VISIT_RADIUS_M {
                    days.push(e.day);
                }
            }
        };
        let dlon = if cos > 1e-6 {
            r_deg / cos
        } else {
            f64::INFINITY
        };
        if dlon >= 90.0 {
            for ((la, _), entries) in &self.cells {
                if (lat_lo..=lat_hi).contains(la) {
                    take(entries);
                }
            }
        } else {
            let mut ranges = vec![(lon - dlon, lon + dlon)];
            if lon - dlon < -180.0 {
                ranges.push((lon - dlon + 360.0, 180.0));
            }
            if lon + dlon > 180.0 {
                ranges.push((-180.0, lon + dlon - 360.0));
            }
            for (lo, hi) in ranges {
                for la in lat_lo..=lat_hi {
                    for lo_cell in cell(lo)..=cell(hi) {
                        if let Some(entries) = self.cells.get(&(la, lo_cell)) {
                            take(entries);
                        }
                    }
                }
            }
        }
        days.sort_unstable();
        days.dedup();
        days
    }

    /// Distinct days near both `first` and `last` (`(lat, lon)`), at least 1.
    pub fn visits(&self, first: (f64, f64), last: (f64, f64)) -> u32 {
        let a = self.days_near(first.0, first.1);
        let b = self.days_near(last.0, last.1);
        let (mut i, mut j, mut n) = (0, 0, 0u32);
        while i < a.len() && j < b.len() {
            match a[i].cmp(&b[j]) {
                std::cmp::Ordering::Less => i += 1,
                std::cmp::Ordering::Greater => j += 1,
                std::cmp::Ordering::Equal => {
                    n += 1;
                    i += 1;
                    j += 1;
                }
            }
        }
        n.max(1)
    }
}

/// The current [`VisitIndex`], rebuilt when the stored points change.
#[derive(Default)]
pub struct VisitCache {
    slot: Mutex<Option<(geometry::PointsFingerprint, Arc<VisitIndex>)>>,
}

impl VisitCache {
    /// The index for the points now stored.
    pub fn index(&self, conn: &Connection) -> Result<Arc<VisitIndex>, StoreError> {
        let print = geometry::points_fingerprint(conn)?;
        let mut slot = self.slot.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some((p, index)) = slot.as_ref()
            && *p == print
        {
            return Ok(Arc::clone(index));
        }
        let index = Arc::new(VisitIndex::build(conn)?);
        *slot = Some((print, Arc::clone(&index)));
        Ok(index)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::Store;
    use crate::store::points::{Source, insert_point};

    fn point(ts_ms: i64, lon: f64) -> NewPoint {
        NewPoint {
            device_id: "d".into(),
            ts_ms,
            utc_offset_min: 60,
            lat: 50.0,
            lon,
            altitude: None,
            horizontal_accuracy: 5.0,
            speed: 5.0,
            course: -1.0,
            source: Source::Phone,
            event: None,
            synthetic: false,
            break_before: false,
            keep: false,
        }
    }

    #[test]
    fn history_visit_index_rebuilds_when_a_deleted_point_id_is_reused() {
        let dir = std::env::temp_dir().join(format!("trackex-geo-visits-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let store = Store::open(&dir.join("hub.sqlite")).unwrap();
        let conn = store.conn();
        // 2026-06-14 and 2026-06-15, 09:00 local: the same two places on both days.
        let (d1, d2) = (1_781_420_400_000, 1_781_506_800_000);
        for t in [d1, d2] {
            insert_point(conn, &point(t, 10.0)).unwrap();
            insert_point(conn, &point(t + 20_000, 10.001)).unwrap();
        }
        let (x0, x1) = ((50.0, 10.0), (50.0, 10.001));
        let cache = VisitCache::default();
        let before = cache.index(conn).unwrap();
        assert_eq!(before.visits(x0, x1), 2);
        assert!(Arc::ptr_eq(&before, &cache.index(conn).unwrap()));

        // Delete the newest point and insert a different one far away: SQLite reuses its id,
        // so count, highest id and id sum stay the same.
        let ids = |c: &Connection| -> (i64, i64, i64) {
            c.query_row("SELECT count(*), max(id), sum(id) FROM points", [], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })
            .unwrap()
        };
        let old_ids = ids(conn);
        let old_print = geometry::points_fingerprint(conn).unwrap();
        conn.execute(
            "DELETE FROM points WHERE id = (SELECT max(id) FROM points)",
            [],
        )
        .unwrap();
        insert_point(conn, &point(d2 + 40_000, 11.0)).unwrap();
        assert_eq!(ids(conn), old_ids);
        assert_ne!(geometry::points_fingerprint(conn).unwrap(), old_print);

        let after = cache.index(conn).unwrap();
        assert!(!Arc::ptr_eq(&before, &after));
        assert_eq!(after.visits(x0, x1), 1);
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
