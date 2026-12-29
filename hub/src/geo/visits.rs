//! The interface 4 `visits` count: the number of distinct days with a displayed point within
//! `VISIT_RADIUS_M` of a line's first vertex and one within that radius of its last vertex.
//!
//! The index holds every displayed point in a grid of about 55 m cells. It is kept per day: a
//! read re-indexes only the days whose generation in `day_index` moved since the last read (every
//! insert, update or deletion of a point raises its day's generation), so an upload during an
//! import costs the days it touched, not a scan of every point. It lives in memory only: after a
//! start the background fills it in short steps (`api::warm`), and until then a request does not
//! read more than its own point budget ([`VisitCache::index_within`]).

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, PoisonError};

use rusqlite::Connection;

use crate::store::StoreError;
use crate::store::geometry;
use crate::store::points::NewPoint;

use super::segments::displayed;
use super::{EARTH_RADIUS_M, VISIT_RADIUS_M, haversine_m, parse_date};

const CELL_DEG: f64 = 0.0005;

#[derive(Clone, Copy)]
struct Entry {
    lat: f64,
    lon: f64,
    day: i64,
}

/// Displayed points of every day in a lat/lon grid.
#[derive(Clone, Default)]
pub struct VisitIndex {
    cells: HashMap<(i32, i32), Vec<Entry>>,
    /// The cells holding each day's entries, so a day can be taken out again.
    day_cells: HashMap<i64, Vec<(i32, i32)>>,
}

fn cell(v: f64) -> i32 {
    (v / CELL_DEG).floor() as i32
}

impl VisitIndex {
    /// Adds the displayed points of one day (`points` in interface 3 rule 2 order) as day `day`.
    fn add_day(&mut self, points: &[NewPoint], day: i64) {
        let mut touched = HashSet::new();
        for i in displayed(points) {
            let p = &points[i];
            let key = (cell(p.lat), cell(p.lon));
            self.cells.entry(key).or_default().push(Entry {
                lat: p.lat,
                lon: p.lon,
                day,
            });
            touched.insert(key);
        }
        if !touched.is_empty() {
            self.day_cells.insert(day, touched.into_iter().collect());
        }
    }

    /// Takes every entry of day `day` out of the index.
    fn remove_day(&mut self, day: i64) {
        for key in self.day_cells.remove(&day).unwrap_or_default() {
            if let Some(entries) = self.cells.get_mut(&key) {
                entries.retain(|e| e.day != day);
                if entries.is_empty() {
                    self.cells.remove(&key);
                }
            }
        }
    }

    /// The sorted distinct days with a displayed point within `VISIT_RADIUS_M` of `(lat, lon)`.
    fn days_near(&self, lat: f64, lon: f64) -> Vec<i64> {
        self.days_near_with(lat, lon, |entry| {
            haversine_m(lat, lon, entry.lat, entry.lon) <= VISIT_RADIUS_M
        })
    }

    fn days_near_with(
        &self,
        lat: f64,
        lon: f64,
        mut within_radius: impl FnMut(&Entry) -> bool,
    ) -> Vec<i64> {
        let r_deg = (VISIT_RADIUS_M / EARTH_RADIUS_M).to_degrees() * 1.01;
        let (lat_lo, lat_hi) = (cell(lat - r_deg), cell(lat + r_deg));
        let cos = (lat.abs() + r_deg).min(90.0).to_radians().cos();
        let mut found = HashSet::new();
        let mut take = |mut entries: &[Entry]| {
            // Adding and removing whole days keeps each day's entries adjacent in a cell.
            while let Some(first) = entries.first() {
                let day = first.day;
                let end = if entries.get(1).is_some_and(|entry| entry.day == day) {
                    entries.partition_point(|entry| entry.day == day)
                } else {
                    1
                };
                let (same_day, rest) = entries.split_at(end);
                if !found.contains(&day) && same_day.iter().any(&mut within_radius) {
                    found.insert(day);
                }
                entries = rest;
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
        let mut days: Vec<_> = found.into_iter().collect();
        days.sort_unstable();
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

/// The current [`VisitIndex`] and the day generations it was built at.
#[derive(Default)]
pub struct VisitCache {
    slot: Mutex<Slot>,
    /// Held by the one request, or the one step of the background build, bringing the index up to
    /// date, so a second request waits for that instead of reading the same days again.
    refreshing: Arc<tokio::sync::Mutex<()>>,
    /// Test hook run after each day is read, to interleave a commit with a refresh.
    #[cfg(test)]
    pub(crate) after_day: Mutex<Option<Box<dyn FnMut() + Send>>>,
}

#[derive(Default)]
struct Slot {
    generations: HashMap<String, i64>,
    index: Arc<VisitIndex>,
}

impl VisitCache {
    /// The index for the points `conn` sees, re-indexing only the days that changed, however many.
    /// The day list and the points are read in one snapshot: the caller's transaction, or one of
    /// its own when `conn` has none open.
    pub fn index(&self, conn: &Connection) -> Result<Arc<VisitIndex>, StoreError> {
        // Only reads, so dropping it (which rolls back) loses nothing.
        let _snapshot = conn
            .is_autocommit()
            .then(|| conn.unchecked_transaction())
            .transpose()?;
        for (day, generation, count) in self.stale(&geometry::day_generations(conn)?) {
            self.take_day(conn, &day, generation, count)?;
        }
        Ok(self.current())
    }

    /// As [`VisitCache::index`], or `None` with nothing read when the changed days hold more than
    /// `budget` points: after a restart that is the whole history, which no request should wait
    /// for. The API calls it inside one read transaction, so every day is read at one snapshot.
    pub fn index_within(
        &self,
        conn: &Connection,
        budget: i64,
    ) -> Result<Option<Arc<VisitIndex>>, StoreError> {
        let stale = self.stale(&geometry::day_generations(conn)?);
        let points = stale.iter().fold(0i64, |n, d| n.saturating_add(d.2));
        if points > budget {
            return Ok(None);
        }
        for (day, generation, count) in stale {
            self.take_day(conn, &day, generation, count)?;
        }
        Ok(Some(self.current()))
    }

    /// One bounded step of the background build: indexes changed days, newest first, until about
    /// `points` points were read (always at least one day). True when no changed day is left.
    pub fn index_some(&self, conn: &Connection, points: i64) -> Result<bool, StoreError> {
        let mut read = 0i64;
        let stale = self.stale(&geometry::day_generations(conn)?);
        for (day, generation, count) in stale.into_iter().rev() {
            if read >= points {
                return Ok(false);
            }
            self.take_day(conn, &day, generation, count)?;
            read = read.saturating_add(count.max(1));
        }
        Ok(true)
    }

    /// Indexes `day` with the `generation` and point `count` its row in the day list gave. That
    /// generation is never newer than the points read after it, so outside a transaction a commit
    /// in between only makes the next refresh read the day again.
    fn take_day(
        &self,
        conn: &Connection,
        day: &str,
        generation: i64,
        count: i64,
    ) -> Result<(), StoreError> {
        let points = if count > 0 {
            geometry::day_points(conn, day)?
        } else {
            Vec::new()
        };
        self.apply(day, generation, &points);
        #[cfg(test)]
        if let Some(hook) = self
            .after_day
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .as_mut()
        {
            hook();
        }
        Ok(())
    }

    /// Waits for any other refresh of this cache to end; the guard keeps others out until dropped.
    /// It goes with the blocking read, which carries on after a client that hung up.
    pub async fn exclusive(&self) -> tokio::sync::OwnedMutexGuard<()> {
        Arc::clone(&self.refreshing).lock_owned().await
    }

    /// The index as it stands.
    pub fn current(&self) -> Arc<VisitIndex> {
        Arc::clone(
            &self
                .slot
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .index,
        )
    }

    /// Given every day row with its generation and point count ([`geometry::day_generations`]),
    /// takes out the days no longer listed and returns the rows of the days whose generation moved
    /// since they were indexed. A row whose text is no calendar date is never
    /// indexed ([`VisitCache::apply`]), so it is not returned either: it would stay changed.
    fn stale(&self, days: &[(String, i64, i64)]) -> Vec<(String, i64, i64)> {
        let mut slot = self.slot.lock().unwrap_or_else(PoisonError::into_inner);
        let slot = &mut *slot;
        let listed: HashSet<&str> = days.iter().map(|(d, _, _)| d.as_str()).collect();
        let gone: Vec<String> = slot
            .generations
            .keys()
            .filter(|d| !listed.contains(d.as_str()))
            .cloned()
            .collect();
        for day in gone {
            if let Some(n) = parse_date(&day) {
                Arc::make_mut(&mut slot.index).remove_day(n);
            }
            slot.generations.remove(&day);
        }
        days.iter()
            .filter(|(day, generation, _)| slot.generations.get(day) != Some(generation))
            .filter(|(day, _, _)| parse_date(day).is_some())
            .cloned()
            .collect()
    }

    /// Indexes `day` as listed at `generation` with its `points`, in interface 3 rule 2 order.
    fn apply(&self, day: &str, generation: i64, points: &[NewPoint]) {
        // The schema checks the date's shape. The parser also checks calendar validity.
        let Some(n) = parse_date(day) else { return };
        let mut slot = self.slot.lock().unwrap_or_else(PoisonError::into_inner);
        let slot = &mut *slot;
        if slot.generations.get(day) == Some(&generation) {
            return;
        }
        let index = Arc::make_mut(&mut slot.index);
        index.remove_day(n);
        if !points.is_empty() {
            index.add_day(points, n);
        }
        slot.generations.insert(day.to_owned(), generation);
    }
}

#[cfg(test)]
#[path = "visit_tests.rs"]
mod reuse_tests;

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
            import_run: None,
        }
    }

    #[test]
    fn repeated_fixes_need_one_distance_check_per_day() {
        let fixture: serde_json::Value = serde_json::from_str(include_str!(
            "../../../fixtures/overland/valid/overland-batch--minimal-and-unknown-properties.json"
        ))
        .unwrap();
        let coordinates = &fixture["locations"][0]["geometry"]["coordinates"];
        let lon = coordinates[0].as_f64().unwrap();
        let lat = coordinates[1].as_f64().unwrap();
        let points: Vec<_> = (0..128)
            .map(|i| NewPoint {
                lat,
                ..point(i * 1_000, lon)
            })
            .collect();
        let mut index = VisitIndex::default();
        index.add_day(&points, 1);
        index.add_day(&points, 2);

        let mut checks = 0;
        let days = index.days_near_with(lat, lon, |entry| {
            checks += 1;
            entry.lat == lat && entry.lon == lon
        });
        assert_eq!(days, [1, 2]);
        assert_eq!(checks, 2, "repeated fixes consumed extra distance checks");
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

        // A cache that knows nothing yet: over budget nothing is read, and the background steps
        // take the days one by one until a request finds them all.
        let fresh = VisitCache::default();
        assert!(fresh.index_within(conn, 3).unwrap().is_none());
        assert_eq!(fresh.current().visits(x0, x1), 1, "nothing was indexed");
        assert!(!fresh.index_some(conn, 1).unwrap(), "one of two days");
        let rest = fresh.index_within(conn, 2).unwrap().expect("one day left");
        assert_eq!(rest.visits(x0, x1), 2);
        assert!(fresh.index_some(conn, 1).unwrap(), "nothing is left");

        // Delete the newest point and insert a different one far away: SQLite reuses its id,
        // so count, highest id and id sum stay the same.
        let ids = |c: &Connection| -> (i64, i64, i64) {
            c.query_row("SELECT count(*), max(id), sum(id) FROM points", [], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })
            .unwrap()
        };
        let old_ids = ids(conn);
        let old_generations = geometry::day_generations(conn).unwrap();
        conn.execute(
            "DELETE FROM points WHERE id = (SELECT max(id) FROM points)",
            [],
        )
        .unwrap();
        insert_point(conn, &point(d2 + 40_000, 11.0)).unwrap();
        assert_eq!(ids(conn), old_ids);
        assert_ne!(geometry::day_generations(conn).unwrap(), old_generations);

        let after = cache.index(conn).unwrap();
        assert!(!Arc::ptr_eq(&before, &after));
        assert_eq!(after.visits(x0, x1), 1);
        // The earlier index is untouched and a read without changes reuses the current one.
        assert_eq!(before.visits(x0, x1), 2);
        assert!(Arc::ptr_eq(&after, &cache.index(conn).unwrap()));

        // Deleting the last point of a day takes the day out of the index.
        conn.execute("DELETE FROM points WHERE day = '2026-06-14'", [])
            .unwrap();
        assert_eq!(cache.index(conn).unwrap().visits(x0, x1), 1);
        assert_eq!(
            cache.index(conn).unwrap().days_near(50.0, 10.0),
            vec![parse_date("2026-06-15").unwrap()]
        );
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
