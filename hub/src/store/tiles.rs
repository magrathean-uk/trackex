//! Route tiles (migration 6): the Web Mercator bounds of each day's cached geometry and the built
//! tiles with the validator they were built at.

use rusqlite::{Connection, OptionalExtension, params};

use super::StoreError;

/// Lowest tile zoom served.
pub const MIN_ZOOM: u8 = 2;
/// Highest tile zoom served.
pub const MAX_ZOOM: u8 = 16;

/// Padding on bounds, in normalised Mercator units (about 3e-8 is one pixel at the highest zoom),
/// so a vertex on a tile edge counts for both tiles.
const EDGE: f64 = 1e-9;

/// Normalised Web Mercator bounds: x east and y south, both 0..=1.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Bounds {
    pub min_x: f64,
    pub min_y: f64,
    pub max_x: f64,
    pub max_y: f64,
}

impl Bounds {
    /// The inclusive tile ranges `(x0, x1, y0, y1)` these bounds touch at zoom `z`, padded by
    /// `pad` normalised units.
    pub fn tile_range(&self, z: u8, pad: f64) -> (i64, i64, i64, i64) {
        let n = f64::from(1u32 << z);
        let max = i64::from(1u32 << z) - 1;
        let cell = |v: f64| ((v * n).floor() as i64).clamp(0, max);
        (
            cell(self.min_x - pad),
            cell(self.max_x + pad),
            cell(self.min_y - pad),
            cell(self.max_y + pad),
        )
    }
}

/// A day with points whose bounds are missing or were taken at an older generation: the day, its
/// current generation and whether a (stale) bounds row exists.
pub fn stale_days(conn: &Connection) -> Result<Vec<(String, i64, bool)>, StoreError> {
    let mut stmt = conn.prepare_cached(
        "SELECT d.day, d.generation, b.day IS NOT NULL FROM day_index d
         LEFT JOIN day_bounds b ON b.day = d.day
         WHERE d.point_count > 0 AND (b.day IS NULL OR b.generation != d.generation)
         ORDER BY d.day",
    )?;
    let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
    Ok(rows.collect::<Result<_, _>>()?)
}

/// Stores the bounds of `day` taken at `generation`; `None` for a day with no line.
pub fn put_bounds(
    conn: &Connection,
    day: &str,
    generation: i64,
    bounds: Option<Bounds>,
) -> Result<(), StoreError> {
    let b = bounds.map(|b| (b.min_x, b.min_y, b.max_x, b.max_y));
    conn.prepare_cached(
        "INSERT INTO day_bounds (day, generation, min_x, min_y, max_x, max_y)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)
         ON CONFLICT (day) DO UPDATE SET generation = excluded.generation,
             min_x = excluded.min_x, min_y = excluded.min_y,
             max_x = excluded.max_x, max_y = excluded.max_y",
    )?
    .execute(params![
        day,
        generation,
        b.map(|b| b.0),
        b.map(|b| b.1),
        b.map(|b| b.2),
        b.map(|b| b.3)
    ])?;
    Ok(())
}

/// The stored bounds of `day`: `None` without a row, `Some(None)` for a day with no line.
pub fn bounds(conn: &Connection, day: &str) -> Result<Option<Option<Bounds>>, StoreError> {
    Ok(conn
        .prepare_cached("SELECT min_x, min_y, max_x, max_y FROM day_bounds WHERE day = ?1")?
        .query_row(params![day], |r| {
            let min_x: Option<f64> = r.get(0)?;
            Ok(match (min_x, r.get(1)?, r.get(2)?, r.get(3)?) {
                (Some(min_x), Some(min_y), Some(max_x), Some(max_y)) => Some(Bounds {
                    min_x,
                    min_y,
                    max_x,
                    max_y,
                }),
                _ => None,
            })
        })
        .optional()?)
}

/// Every day with points whose bounds touch tile `z/x/y`, ascending, with its generation. Read
/// after [`stale_days`] were refreshed, so every bounds row is current.
pub fn touching(
    conn: &Connection,
    z: u8,
    x: u32,
    y: u32,
) -> Result<Vec<(String, i64)>, StoreError> {
    let n = f64::from(1u32 << z);
    let (x0, x1) = (f64::from(x) / n, (f64::from(x) + 1.0) / n);
    let (y0, y1) = (f64::from(y) / n, (f64::from(y) + 1.0) / n);
    let mut stmt = conn.prepare_cached(
        "SELECT b.day, d.generation FROM day_bounds b JOIN day_index d ON d.day = b.day
         WHERE d.point_count > 0 AND b.min_x IS NOT NULL
           AND b.min_x - ?5 < ?2 AND b.max_x + ?5 >= ?1
           AND b.min_y - ?5 < ?4 AND b.max_y + ?5 >= ?3
         ORDER BY b.day",
    )?;
    let rows = stmt.query_map(params![x0, x1, y0, y1, EDGE], |r| {
        Ok((r.get(0)?, r.get(1)?))
    })?;
    Ok(rows.collect::<Result<_, _>>()?)
}

/// Deletes every stored tile the bounds of `day` touch, at every zoom, and the bounds themselves.
/// The range is padded twice as wide as [`touching`], so no tile that counted the day survives.
pub fn forget_day(conn: &Connection, day: &str) -> Result<(), StoreError> {
    if let Some(Some(b)) = bounds(conn, day)? {
        let mut del = conn.prepare_cached(
            "DELETE FROM tiles WHERE z = ?1 AND x BETWEEN ?2 AND ?3 AND y BETWEEN ?4 AND ?5",
        )?;
        for z in MIN_ZOOM..=MAX_ZOOM {
            let (x0, x1, y0, y1) = b.tile_range(z, 2.0 * EDGE);
            del.execute(params![z, x0, x1, y0, y1])?;
        }
    }
    conn.prepare_cached("DELETE FROM day_bounds WHERE day = ?1")?
        .execute(params![day])?;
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
