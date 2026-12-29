//! Route tiles (migration 6): boxes around each day's stored points, one per 1/8-degree cell and
//! widened by the longest drawn segment (an R*Tree kept by insert triggers and taken again by the
//! deletion paths), and the built tiles with the validator they were built at, kept within a row
//! and byte budget (migration 10).

use std::collections::BTreeSet;

use rusqlite::types::ValueRef;
use rusqlite::{Connection, OptionalExtension, params};

use super::StoreError;

/// Lowest tile zoom served.
pub const MIN_ZOOM: u8 = 2;
/// Highest tile zoom served.
pub const MAX_ZOOM: u8 = 16;

/// Padding on boxes and tiles, in degrees: about two pixels at the highest zoom, so a vertex on a
/// tile edge counts for both tiles.
const PAD_DEG: f64 = 2e-5;

/// A box in degrees.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Bounds {
    pub min_lon: f64,
    pub max_lon: f64,
    pub min_lat: f64,
    pub max_lat: f64,
}

impl Bounds {
    /// The inclusive tile ranges `(x0, x1, y0, y1)` these bounds touch at zoom `z`, padded by
    /// `pad` degrees.
    pub fn tile_range(&self, z: u8, pad: f64) -> (i64, i64, i64, i64) {
        let n = f64::from(1u32 << z);
        let max = i64::from(1u32 << z) - 1;
        let cell = |v: f64| ((v * n).floor() as i64).clamp(0, max);
        let x = |lon: f64| (lon.clamp(-180.0, 180.0) + 180.0) / 360.0;
        (
            cell(x(self.min_lon - pad)),
            cell(x(self.max_lon + pad)),
            cell(mercator_y(self.max_lat + pad)),
            cell(mercator_y(self.min_lat - pad)),
        )
    }

    /// The box of tile `z/x/y` in degrees; the edge rows reach the poles, where the projection
    /// clamps.
    pub fn of_tile(z: u8, x: u32, y: u32) -> Self {
        let n = f64::from(1u32 << z);
        let lat = |row: u32| -> f64 {
            if row == 0 {
                90.0
            } else if row == 1u32 << z {
                -90.0
            } else {
                (std::f64::consts::PI * (1.0 - 2.0 * f64::from(row) / n))
                    .sinh()
                    .atan()
                    .to_degrees()
            }
        };
        Self {
            min_lon: f64::from(x) / n * 360.0 - 180.0,
            max_lon: f64::from(x + 1) / n * 360.0 - 180.0,
            min_lat: lat(y + 1),
            max_lat: lat(y),
        }
    }
}

/// Normalised Web Mercator y (0 north, 1 south) of `lat`, clamped as the tiles clamp it.
fn mercator_y(lat: f64) -> f64 {
    let r = lat.clamp(-85.051_128_78, 85.051_128_78).to_radians();
    ((1.0 - (r.tan() + 1.0 / r.cos()).ln() / std::f64::consts::PI) / 2.0).clamp(0.0, 1.0)
}

/// Box ids per day: a day's boxes have ids `jd * DAY_ID_SPAN .. (jd + 1) * DAY_ID_SPAN` (`jd` its
/// Julian day number), one per 1/8-degree cell (migration 6).
const DAY_ID_SPAN: i64 = 1 << 24;

/// The box rows of `day` taken from its points, exactly as the migration and its triggers take
/// them: `?1` the day.
const RETAKE_SQL: &str = "INSERT INTO day_bounds (id, min_lon, max_lon, min_lat, max_lat, day)
     SELECT id, min(lon - d), max(lon + d), min(lat) - 0.05, max(lat) + 0.05, ?1
     FROM (
         SELECT lat, lon,
             CAST(julianday(?1) AS INTEGER) * 16777216
                 + ((CAST(lat * 8 AS INTEGER) - (lat * 8 < CAST(lat * 8 AS INTEGER))) + 720) * 2881
                 + ((CAST(lon * 8 AS INTEGER) - (lon * 8 < CAST(lon * 8 AS INTEGER))) + 1440) AS id,
             CASE WHEN abs(lat) < 45 THEN 0.07 WHEN abs(lat) < 60 THEN 0.1
                 WHEN abs(lat) < 70 THEN 0.14 WHEN abs(lat) < 80 THEN 0.27 ELSE 0.6 END AS d
         FROM points WHERE day = ?1 AND abs(lat) < 85.1
     )
     GROUP BY id";

/// The ids of the boxes of `day`, read by range from the R*Tree's `_rowid` shadow table (the
/// R*Tree itself only looks an id up by equality).
fn box_ids(conn: &Connection, day: &str) -> Result<Vec<i64>, StoreError> {
    let mut stmt = conn.prepare_cached(
        "SELECT rowid FROM day_bounds_rowid
         WHERE rowid >= CAST(julianday(?1) AS INTEGER) * ?2
           AND rowid < (CAST(julianday(?1) AS INTEGER) + 1) * ?2",
    )?;
    let rows = stmt.query_map(params![day, DAY_ID_SPAN], |r| r.get(0))?;
    Ok(rows.collect::<Result<_, _>>()?)
}

/// Takes the boxes of `day` again from its remaining points (none: no row). The deletion paths
/// call it after the tiles of the old boxes were forgotten; inserts only widen them (the trigger).
pub fn retake_bounds(conn: &Connection, day: &str) -> Result<(), StoreError> {
    retake_bounds_batch(conn, [day])
}

/// [`retake_bounds`] for every one of `days`, then [`clear_spare_cells`] once at the end instead of
/// once a day, all or nothing (a savepoint, so it also works inside a transaction): no box is taken
/// out without the bytes it left being cleared before the commit.
pub fn retake_bounds_batch<'a>(
    conn: &Connection,
    days: impl IntoIterator<Item = &'a str>,
) -> Result<(), StoreError> {
    in_savepoint(conn, "retake_bounds", || {
        let mut del = conn.prepare_cached("DELETE FROM day_bounds WHERE id = ?1")?;
        let mut retake = conn.prepare_cached(RETAKE_SQL)?;
        let mut taken = false;
        for day in days {
            for id in box_ids(conn, day)? {
                del.execute(params![id])?;
            }
            retake.execute(params![day])?;
            taken = true;
        }
        if taken {
            clear_spare_cells(conn)?;
        }
        Ok(())
    })
}

/// Runs `work` in the savepoint `name`, released when it succeeds and rolled back when it fails.
fn in_savepoint(
    conn: &Connection,
    name: &str,
    work: impl FnOnce() -> Result<(), StoreError>,
) -> Result<(), StoreError> {
    conn.execute_batch(&format!("SAVEPOINT {name}"))?;
    let done = work().and_then(|()| Ok(conn.execute_batch(&format!("RELEASE {name}"))?));
    if done.is_err() {
        let _ = conn.execute_batch(&format!("ROLLBACK TO {name}; RELEASE {name}"));
    }
    done
}

/// Overwrites the unused end of every node of the `day_bounds` R*Tree and returns how many nodes
/// held something there. SQLite takes a box out by moving the later ones down and lowering the
/// count, so the last box stays readable in the file although the node no longer counts it, and
/// secure delete never sees it. Without this the corners of a deleted day's box, a known margin
/// around its outermost points, would outlive the day. Every node is looked at, because a box
/// that only grew can have left its old copy in any of them; the tree holds a few thousand small
/// nodes at most.
pub fn clear_spare_cells(conn: &Connection) -> Result<usize, StoreError> {
    let mut stale: Vec<(i64, Vec<u8>)> = Vec::new();
    {
        let mut stmt = conn.prepare_cached("SELECT nodeno, data FROM day_bounds_node")?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let ValueRef::Blob(node) = row.get_ref(1)? else {
                continue;
            };
            if let Some(cleared) = without_spare_cells(node) {
                stale.push((row.get(0)?, cleared));
            }
        }
    }
    let mut update =
        conn.prepare_cached("UPDATE day_bounds_node SET data = ?2 WHERE nodeno = ?1")?;
    for (nodeno, node) in &stale {
        update.execute(params![nodeno, node])?;
    }
    Ok(stale.len())
}

/// `node` with the bytes after its last counted cell zeroed; `None` when they are zero already or
/// the node is too short for its count.
fn without_spare_cells(node: &[u8]) -> Option<Vec<u8>> {
    let count = usize::from(u16::from_be_bytes(node.get(2..4)?.try_into().ok()?));
    let used = 4 + count * NODE_CELL_BYTES;
    if node.get(used..)?.iter().all(|&b| b == 0) {
        return None;
    }
    let mut cleared = node.to_vec();
    cleared[used..].fill(0);
    Some(cleared)
}

/// The stored boxes of `day`.
pub fn day_boxes(conn: &Connection, day: &str) -> Result<Vec<Bounds>, StoreError> {
    let mut stmt = conn.prepare_cached(
        "SELECT min_lon, max_lon, min_lat, max_lat FROM day_bounds WHERE id = ?1",
    )?;
    let mut out = Vec::new();
    for id in box_ids(conn, day)? {
        if let Some(b) = stmt
            .query_row(params![id], |r| {
                Ok(Bounds {
                    min_lon: r.get(0)?,
                    max_lon: r.get(1)?,
                    min_lat: r.get(2)?,
                    max_lat: r.get(3)?,
                })
            })
            .optional()?
        {
            out.push(b);
        }
    }
    Ok(out)
}

/// The query of [`root_bounds`]: the R*Tree's root node, one row by its key.
pub const ROOT_NODE_SQL: &str = "SELECT data FROM day_bounds_node WHERE nodeno = 1";

/// The bounds of every box in `day_bounds`, read from the R*Tree's root node alone (one row of
/// its `_node` shadow table, never a scan of the boxes). SQLite keeps each parent cell the tight
/// union of its children on insert and on delete, so the union of the root's cells is the bound of
/// every row; `None` for an empty tree. A node that cannot be read as a root node also gives
/// `None` (logged once on stderr), never a scan.
pub fn root_bounds(conn: &Connection) -> Result<Option<Bounds>, StoreError> {
    let node: Option<Vec<u8>> = conn
        .prepare_cached(ROOT_NODE_SQL)?
        .query_row([], |r| r.get(0))
        .optional()?;
    let Some(node) = node else {
        return Ok(None);
    };
    match parse_root_node(&node) {
        Some(bounds) => Ok(bounds),
        None => {
            static LOGGED: std::sync::Once = std::sync::Once::new();
            LOGGED.call_once(|| {
                crate::api::log_stderr("trackex-hub: day_bounds root node is not readable");
            });
            Ok(None)
        }
    }
}

/// Bytes of one cell of a `day_bounds` node: an 8-byte rowid and four 4-byte coordinates.
const NODE_CELL_BYTES: usize = 8 + 4 * 4;

/// The union of the cells of an R*Tree root node: a 2-byte big-endian depth, a 2-byte big-endian
/// cell count, then per cell an 8-byte big-endian rowid and `min_lon, max_lon, min_lat, max_lat`
/// as 4-byte big-endian IEEE f32. `Some(None)` for no cell; `None` for a node too short for its
/// cell count or holding a non-finite coordinate.
fn parse_root_node(node: &[u8]) -> Option<Option<Bounds>> {
    let count = usize::from(u16::from_be_bytes(node.get(2..4)?.try_into().ok()?));
    let cells = node.get(4..)?.get(..count.checked_mul(NODE_CELL_BYTES)?)?;
    let mut union: Option<Bounds> = None;
    for cell in cells.as_chunks::<NODE_CELL_BYTES>().0 {
        let f = |i: usize| {
            let at = 8 + 4 * i;
            f64::from(f32::from_be_bytes(
                cell[at..at + 4].try_into().expect("4 bytes"),
            ))
        };
        let b = Bounds {
            min_lon: f(0),
            max_lon: f(1),
            min_lat: f(2),
            max_lat: f(3),
        };
        if ![b.min_lon, b.max_lon, b.min_lat, b.max_lat]
            .iter()
            .all(|v| v.is_finite())
        {
            return None;
        }
        union = Some(match union {
            None => b,
            Some(u) => Bounds {
                min_lon: u.min_lon.min(b.min_lon),
                max_lon: u.max_lon.max(b.max_lon),
                min_lat: u.min_lat.min(b.min_lat),
                max_lat: u.max_lat.max(b.max_lat),
            },
        });
    }
    Some(union)
}

/// The query of [`touching`]: an R*Tree range search for the boxes that touch the tile, then the
/// generation of each distinct day. A day before year 1 is left out ([`crate::geo::FIRST_DATE`]):
/// the phone refuses a whole tile whose day list names one.
pub const TOUCHING_SQL: &str = "SELECT d.day, d.generation FROM day_index d
     WHERE d.point_count > 0 AND d.day IN (
         SELECT b.day FROM day_bounds b
         WHERE b.max_lon >= ?1 AND b.min_lon <= ?2 AND b.max_lat >= ?3 AND b.min_lat <= ?4
           AND b.day >= '0001-01-01')
     ORDER BY d.day";

/// Every day with points with a box touching tile `z/x/y`, ascending, with its generation.
pub fn touching(
    conn: &Connection,
    z: u8,
    x: u32,
    y: u32,
) -> Result<Vec<(String, i64)>, StoreError> {
    let t = Bounds::of_tile(z, x, y);
    let mut stmt = conn.prepare_cached(TOUCHING_SQL)?;
    let rows = stmt.query_map(
        params![
            t.min_lon - PAD_DEG,
            t.max_lon + PAD_DEG,
            t.min_lat - PAD_DEG,
            t.max_lat + PAD_DEG
        ],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    Ok(rows.collect::<Result<_, _>>()?)
}

/// Deletes every stored tile a box of `day` touches, at every zoom. The ranges are padded twice
/// as wide as [`touching`], so no tile that counted the day survives. The boxes themselves stay
/// (the deletion paths take them again with [`retake_bounds`]).
pub fn forget_day(conn: &Connection, day: &str) -> Result<(), StoreError> {
    let boxes = day_boxes(conn, day)?;
    if boxes.is_empty() {
        return Ok(());
    }
    let mut del = conn.prepare_cached(
        "DELETE FROM tiles WHERE z = ?1 AND x BETWEEN ?2 AND ?3 AND y BETWEEN ?4 AND ?5",
    )?;
    for z in MIN_ZOOM..=MAX_ZOOM {
        // Boxes of one day often share a tile range at low zooms.
        let ranges: BTreeSet<_> = boxes
            .iter()
            .map(|b| b.tile_range(z, 2.0 * PAD_DEG))
            .collect();
        for (x0, x1, y0, y1) in ranges {
            del.execute(params![z, x0, x1, y0, y1])?;
        }
    }
    Ok(())
}

/// The stored tile `z/x/y`: its validator and payload.
pub fn get(
    conn: &Connection,
    z: u8,
    x: u32,
    y: u32,
) -> Result<Option<(String, Vec<u8>)>, StoreError> {
    Ok(conn
        .prepare_cached("SELECT etag, payload FROM tiles WHERE z = ?1 AND x = ?2 AND y = ?3")?
        .query_row(params![z, x, y], |r| Ok((r.get(0)?, r.get(1)?)))
        .optional()?)
}

/// Most tiles the cache keeps (migration 10).
pub const MAX_STORED_TILES: i64 = 20_000;
/// Most payload bytes the cache keeps: about 300 of the densest city tiles measured (1.83 MiB
/// over nine), far more of ordinary ones.
pub const MAX_STORED_TILE_BYTES: i64 = 64 << 20;

/// A tile cache budget: rows and payload bytes.
#[derive(Clone, Copy, Debug)]
pub struct Budget {
    pub rows: i64,
    pub bytes: i64,
}

/// The budget the hub runs with.
pub const BUDGET: Budget = Budget {
    rows: MAX_STORED_TILES,
    bytes: MAX_STORED_TILE_BYTES,
};

/// Replaces the stored tile `z/x/y` within [`BUDGET`].
pub fn put(
    conn: &Connection,
    z: u8,
    x: u32,
    y: u32,
    etag: &str,
    payload: &[u8],
) -> Result<(), StoreError> {
    put_within(conn, (z, x, y), etag, payload, BUDGET)
}

/// Replaces the stored tile `z/x/y`, then takes out the tiles put longest ago until the cache is
/// within `budget` again, all or nothing (a savepoint, so it also works inside a transaction).
pub fn put_within(
    conn: &Connection,
    (z, x, y): (u8, u32, u32),
    etag: &str,
    payload: &[u8],
    budget: Budget,
) -> Result<(), StoreError> {
    in_savepoint(conn, "tile_put", || {
        put_and_evict(conn, (z, x, y), etag, payload, budget)
    })
}

/// Most tiles one eviction step looks at and takes out.
const EVICTION_BATCH: i64 = 256;

fn put_and_evict(
    conn: &Connection,
    (z, x, y): (u8, u32, u32),
    etag: &str,
    payload: &[u8],
    budget: Budget,
) -> Result<(), StoreError> {
    conn.prepare_cached("UPDATE tile_cache_state SET last_stored = last_stored + 1")?
        .execute([])?;
    conn.prepare_cached(
        "INSERT INTO tiles (z, x, y, etag, payload, stored)
         VALUES (?1, ?2, ?3, ?4, ?5, (SELECT last_stored FROM tile_cache_state))
         ON CONFLICT (z, x, y) DO UPDATE
         SET etag = excluded.etag, payload = excluded.payload, stored = excluded.stored",
    )?
    .execute(params![z, x, y, etag, payload])?;
    loop {
        let size = cache_size(conn)?;
        // The tile just put is the newest, so it goes last: only when it alone is over budget.
        if size.0 <= budget.rows && size.1 <= budget.bytes {
            return Ok(());
        }
        let oldest: Vec<i64> = conn
            .prepare_cached("SELECT length(payload) FROM tiles ORDER BY stored LIMIT ?1")?
            .query_map(params![EVICTION_BATCH], |r| r.get(0))?
            .collect::<Result<_, _>>()?;
        if oldest.is_empty() {
            return Ok(());
        }
        conn.prepare_cached(
            "DELETE FROM tiles WHERE (z, x, y) IN
                 (SELECT z, x, y FROM tiles ORDER BY stored LIMIT ?1)",
        )?
        .execute(params![
            i64::try_from(eviction_count(&oldest, size, budget)).expect("at most a batch")
        ])?;
    }
}

/// How many of the oldest tiles, of payload `lengths` (oldest first), must go for a cache of
/// `(rows, bytes)` to be within `budget` in both; all of them when that is not enough.
fn eviction_count(lengths: &[i64], (mut rows, mut bytes): (i64, i64), budget: Budget) -> usize {
    lengths
        .iter()
        .take_while(|&&length| {
            let over = rows > budget.rows || bytes > budget.bytes;
            rows -= 1;
            bytes -= length;
            over
        })
        .count()
}

/// The stored tiles and their payload bytes, from the totals migration 10 keeps.
pub fn cache_size(conn: &Connection) -> Result<(i64, i64), StoreError> {
    Ok(conn
        .prepare_cached("SELECT tile_rows, tile_bytes FROM tile_cache_state")?
        .query_row([], |r| Ok((r.get(0)?, r.get(1)?)))?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tiles_box_of_a_tile_round_trips_through_its_range() {
        for (z, x, y) in [
            (2u8, 1u32, 2u32),
            (13, 4528, 2864),
            (16, 0, 0),
            (16, 65535, 65535),
        ] {
            let b = Bounds::of_tile(z, x, y);
            let (x0, x1, y0, y1) = b.tile_range(z, -1e-9);
            assert_eq!(
                (x0, x1, y0, y1),
                (x.into(), x.into(), y.into(), y.into()),
                "{z}/{x}/{y}"
            );
        }
    }

    fn node(cells: &[(i64, [f32; 4])]) -> Vec<u8> {
        let mut n = vec![0, 1];
        n.extend((cells.len() as u16).to_be_bytes());
        for (id, b) in cells {
            n.extend(id.to_be_bytes());
            for v in b {
                n.extend(v.to_be_bytes());
            }
        }
        n
    }

    #[test]
    fn tiles_root_node_unions_its_cells() {
        let n = node(&[(1, [1.0, 2.0, 10.0, 11.0]), (2, [-3.5, 0.5, 9.0, 12.5])]);
        let b = parse_root_node(&n).unwrap().unwrap();
        assert_eq!(
            (b.min_lon, b.max_lon, b.min_lat, b.max_lat),
            (-3.5, 2.0, 9.0, 12.5)
        );
        assert_eq!(parse_root_node(&node(&[])), Some(None));
    }

    #[test]
    fn tiles_root_node_that_is_short_or_not_finite_is_unreadable() {
        let n = node(&[(1, [1.0, 2.0, 10.0, 11.0])]);
        assert_eq!(parse_root_node(&n[..n.len() - 1]), None);
        assert_eq!(parse_root_node(&n[..3]), None);
        assert_eq!(parse_root_node(&[]), None);
        assert_eq!(without_spare_cells(&n[..3]), None);
        assert_eq!(without_spare_cells(&n[..n.len() - 1]), None);
        assert_eq!(
            parse_root_node(&node(&[(1, [f32::NAN, 2.0, 10.0, 11.0])])),
            None
        );
    }

    #[test]
    fn tiles_root_bounds_equal_the_scan_after_inserts_and_after_a_day_is_retaken() {
        // Review input (B5): the bounds come from the R*Tree root node, which SQLite keeps the
        // tight union of the rows on insert and on delete.
        let dir = std::env::temp_dir().join(format!("trackex-root-bounds-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let store = crate::store::Store::open(&dir.join("hub.sqlite")).unwrap();
        let conn = store.conn();
        assert_eq!(root_bounds(conn).unwrap(), None);
        let insert = |day: &str, lat: f64, lon: f64, ts: i64| {
            conn.execute(
                "INSERT INTO points (device_id, ts_ms, utc_offset_min, day, lat, lon,
                 horizontal_accuracy, speed, course, source, synthetic, break_before, keep)
                 VALUES ('d', ?1, 0, ?2, ?3, ?4, 5.0, 5.0, -1.0, 'phone', 0, 0, 0)",
                params![ts, day, lat, lon],
            )
            .unwrap();
        };
        let scan = || -> Bounds {
            conn.query_row(
                "SELECT min(min_lon), max(max_lon), min(min_lat), max(max_lat) FROM day_bounds",
                [],
                |r| {
                    Ok(Bounds {
                        min_lon: r.get(0)?,
                        max_lon: r.get(1)?,
                        min_lat: r.get(2)?,
                        max_lat: r.get(3)?,
                    })
                },
            )
            .unwrap()
        };
        let depth = || -> u16 {
            let d: Vec<u8> = conn.query_row(ROOT_NODE_SQL, [], |r| r.get(0)).unwrap();
            u16::from_be_bytes([d[0], d[1]])
        };
        // A grid of 1/8-degree cells on one day, in a pseudo-random order, in one transaction:
        // only this setup, so the later insert and delete are still committed one by one.
        let grid = conn.unchecked_transaction().unwrap();
        for i in 0..6_000i64 {
            let j = (i * 7_919) % 6_000;
            insert(
                "2026-06-10",
                -30.0 + (j / 100) as f64 * 0.125 + 0.01,
                -20.0 + (j % 100) as f64 * 0.125 + 0.01,
                1_000 + i,
            );
        }
        grid.commit().unwrap();
        assert!(depth() >= 2, "tree depth {}", depth());
        assert_eq!(root_bounds(conn).unwrap(), Some(scan()));
        // The outermost day: far from the grid in both directions.
        insert("2026-06-11", 70.0, 150.0, 99_000);
        let wide = root_bounds(conn).unwrap().unwrap();
        assert_eq!(Some(wide), Some(scan()));
        assert!(wide.max_lon > 150.0 && wide.max_lat > 70.0);
        conn.execute("DELETE FROM points WHERE day = '2026-06-11'", [])
            .unwrap();
        retake_bounds(conn, "2026-06-11").unwrap();
        let narrow = root_bounds(conn).unwrap().unwrap();
        assert_eq!(narrow, scan());
        assert!(narrow.max_lon < 0.0 && narrow.max_lat < 10.0, "{narrow:?}");
        drop(store);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[cfg(test)]
#[path = "tile_tests.rs"]
mod batch_tests;
