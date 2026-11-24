//! Route tiles (migration 6): boxes around each day's stored points, one per 1/8-degree cell and
//! widened by the longest drawn segment (an R*Tree kept by insert triggers and taken again by the
//! deletion paths), and the built tiles with the validator they were built at.

use std::collections::BTreeSet;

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
                 WHEN abs(lat) < 70 THEN 0.14 WHEN abs(lat) < 80 THEN 0.27
                 WHEN abs(lat) < 85 THEN 0.6 ELSE 360.0 END AS d
         FROM points WHERE day = ?1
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
    let mut del = conn.prepare_cached("DELETE FROM day_bounds WHERE id = ?1")?;
    for id in box_ids(conn, day)? {
        del.execute(params![id])?;
    }
    conn.prepare_cached(RETAKE_SQL)?.execute(params![day])?;
    Ok(())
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

/// The query of [`touching`]: an R*Tree range search for the boxes that touch the tile, then the
/// generation of each distinct day.
pub const TOUCHING_SQL: &str = "SELECT d.day, d.generation FROM day_index d
     WHERE d.point_count > 0 AND d.day IN (
         SELECT b.day FROM day_bounds b
         WHERE b.max_lon >= ?1 AND b.min_lon <= ?2 AND b.max_lat >= ?3 AND b.min_lat <= ?4)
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

/// Replaces the stored tile `z/x/y`.
pub fn put(
    conn: &Connection,
    z: u8,
    x: u32,
    y: u32,
    etag: &str,
    payload: &[u8],
) -> Result<(), StoreError> {
    conn.prepare_cached(
        "INSERT INTO tiles (z, x, y, etag, payload) VALUES (?1, ?2, ?3, ?4, ?5)
         ON CONFLICT (z, x, y) DO UPDATE SET etag = excluded.etag, payload = excluded.payload",
    )?
    .execute(params![z, x, y, etag, payload])?;
    Ok(())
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
}
