//! Repair hints (#137) and publication of finished builds (#138). Synthetic coordinates only.

use super::*;
use crate::geo::tiles::normalised;
use crate::store::Store;
use crate::store::points::{Source, insert_point};
use crate::store::tiles;

const DAY: &str = "2026-06-14";

type StoredLevel = (Option<(String, u32)>, Option<Vec<u8>>);

struct Temp {
    store: Store,
    dir: std::path::PathBuf,
}

impl Temp {
    /// A store holding three fixes of [`DAY`].
    fn new(tag: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("trackex-geo-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let store = Store::open(&dir.join("hub.sqlite")).unwrap();
        for i in 0..3 {
            insert_point(store.conn(), &point(i)).unwrap();
        }
        Self { store, dir }
    }

    fn conn(&self) -> &Connection {
        self.store.conn()
    }

    /// Every stored row of [`DAY`], level by level.
    fn rows(&self) -> Vec<StoredLevel> {
        (0..4u8)
            .map(|level| {
                (
                    geometry::get(self.conn(), DAY, level).unwrap(),
                    geometry::get_boxes(self.conn(), DAY, level).unwrap(),
                )
            })
            .collect()
    }

    fn build(&self) -> DayBuilt {
        build_levels(read_day(self.conn(), DAY).unwrap())
    }

    /// Stores a tile that the boxes of [`DAY`] touch.
    fn keep_tile(&self) {
        let (nx, ny) = normalised(50.0, 10.001).unwrap();
        let n = f64::from(1u32 << 12);
        tiles::put(
            self.conn(),
            12,
            (nx * n) as u32,
            (ny * n) as u32,
            "tag",
            b"x",
        )
        .unwrap();
    }

    fn tile_rows(&self) -> i64 {
        tiles::cache_size(self.conn()).unwrap().0
    }

    fn geometry_revision(&self) -> i64 {
        self.conn()
            .query_row(
                "SELECT geometry_revision FROM tile_summary_state",
                [],
                |r| r.get(0),
            )
            .unwrap()
    }
}

impl Drop for Temp {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn point(i: i64) -> NewPoint {
    NewPoint {
        device_id: "d".into(),
        ts_ms: 1_781_420_400_000 + i * 20_000,
        utc_offset_min: 0,
        lat: 50.0,
        lon: 10.0 + i as f64 * 0.001,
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

/// The warmer and a tracks read build the same generation: the second publication writes nothing,
/// so the tile drawn in between stays.
#[test]
fn tiles_a_duplicate_build_keeps_the_fresh_tile() {
    let t = Temp::new("duplicate");
    let (first, second) = (t.build(), t.build());
    assert!(write_built(t.conn(), &first).unwrap());
    t.keep_tile();
    let (rows, revision) = (t.rows(), t.geometry_revision());
    assert!(write_built(t.conn(), &second).unwrap());
    assert_eq!(t.tile_rows(), 1, "the duplicate evicted the tile");
    assert_eq!(t.geometry_revision(), revision, "the rows were rewritten");
    assert_eq!(t.rows(), rows);
}

/// An ingest between two builds: the stale one writes nothing and the newer one is published.
#[test]
fn history_a_changed_day_is_still_published_after_an_equal_build() {
    let t = Temp::new("changed");
    assert!(write_built(t.conn(), &t.build()).unwrap());
    let stale = t.build();
    insert_point(t.conn(), &point(3)).unwrap();
    assert!(!write_built(t.conn(), &stale).unwrap());
    assert!(write_built(t.conn(), &t.build()).unwrap());
    let text = geometry::get(t.conn(), DAY, 0).unwrap().unwrap().0;
    assert!(text.contains("10.003"), "{text}");
}

/// Every kind of damage at one level is rebuilt, though the generation has not moved.
#[test]
fn history_damaged_rows_are_published_again() {
    let t = Temp::new("damaged");
    assert!(write_built(t.conn(), &t.build()).unwrap());
    let good = t.rows();
    for damage in [
        "UPDATE day_geometry SET geojson = 'unreadable' WHERE level = 2",
        "UPDATE day_geometry SET geojson = CAST(x'ff' AS TEXT) WHERE level = 2",
        "UPDATE day_geometry SET vertex_count = 99 WHERE level = 3",
        "UPDATE day_line_boxes SET boxes = x'00' WHERE level = 1",
        "DELETE FROM day_line_boxes WHERE level = 1",
        "DELETE FROM day_geometry WHERE level = 3",
    ] {
        t.conn().execute(damage, []).unwrap();
        assert!(write_built(t.conn(), &t.build()).unwrap(), "{damage}");
        assert_eq!(t.rows(), good, "{damage}");
    }
}

/// A publication that fails half way leaves the damaged rows as they were, for the next try.
#[test]
fn history_a_failed_publication_changes_nothing() {
    let t = Temp::new("fault");
    assert!(write_built(t.conn(), &t.build()).unwrap());
    t.conn()
        .execute("DELETE FROM day_line_boxes WHERE level = 1", [])
        .unwrap();
    let damaged = t.rows();
    t.conn()
        .execute_batch(
            "CREATE TEMP TRIGGER refuse BEFORE INSERT ON day_geometry WHEN NEW.level = 2
             BEGIN SELECT RAISE(ABORT, 'synthetic fault'); END",
        )
        .unwrap();
    assert!(write_built(t.conn(), &t.build()).is_err());
    assert_eq!(t.rows(), damaged);
    t.conn().execute_batch("DROP TRIGGER refuse").unwrap();
    assert!(write_built(t.conn(), &t.build()).unwrap());
    assert!(geometry::is_warm(t.conn(), DAY, 1).unwrap());
}

/// A hinted day with readable text but no box row at any one level is picked for repair.
#[test]
fn tiles_a_hinted_day_missing_a_box_row_is_cold() {
    let t = Temp::new("box-hint");
    assert!(write_built(t.conn(), &t.build()).unwrap());
    assert!(next_cold(t.conn(), Some(DAY), None).unwrap().is_none());
    for level in 0..4u8 {
        t.conn()
            .execute("DELETE FROM day_line_boxes WHERE level = ?1", [level])
            .unwrap();
        assert!(warm_lines(t.conn(), DAY, level).unwrap().is_some());
        let next = next_cold(t.conn(), Some(DAY), None)
            .unwrap()
            .unwrap_or_else(|| panic!("level {level}: the hint was dropped"));
        assert!(next.hinted);
        assert!(write_built(t.conn(), &build_levels(next.read.unwrap())).unwrap());
        assert!(next_cold(t.conn(), Some(DAY), None).unwrap().is_none());
    }
}

/// A day emptied of points is served as empty by the lookup the day endpoints use, and a finished
/// build of it can be published again and again.
#[test]
fn history_an_emptied_day_reads_as_empty() {
    let t = Temp::new("emptied");
    assert!(write_built(t.conn(), &t.build()).unwrap());
    let before = t.build();
    // As the deletion paths leave a day: no points and no geometry, its day row kept.
    t.conn().execute("DELETE FROM points", []).unwrap();
    geometry::clear_day(t.conn(), DAY).unwrap();
    assert!(!write_built(t.conn(), &before).unwrap());
    for level in 0..4u8 {
        assert_eq!(
            cached_lines(t.conn(), DAY, level).unwrap(),
            (Vec::new(), 0),
            "level {level}"
        );
    }
    assert!(t.rows().iter().all(|row| *row == (None, None)));
    assert!(write_built(t.conn(), &t.build()).unwrap());
    assert!(write_built(t.conn(), &t.build()).unwrap());
    assert!(t.rows().iter().all(|row| *row == (None, None)));
}
