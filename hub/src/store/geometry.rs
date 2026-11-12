//! Cached simplified geometry per local day and level.

use rusqlite::{Connection, OptionalExtension, params};

use super::StoreError;

/// Replaces the geometry of `day` at `level`.
pub fn put(
    conn: &Connection,
    day: &str,
    level: u8,
    geojson: &str,
    vertex_count: u32,
) -> Result<(), StoreError> {
    conn.execute(
        "INSERT INTO day_geometry (day, level, geojson, vertex_count) VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT (day, level) DO UPDATE
         SET geojson = excluded.geojson, vertex_count = excluded.vertex_count",
        params![day, level, geojson, vertex_count],
    )?;
    Ok(())
}

/// The geometry of `day` at `level` and its vertex count, if built.
pub fn get(conn: &Connection, day: &str, level: u8) -> Result<Option<(String, u32)>, StoreError> {
    Ok(conn
        .query_row(
            "SELECT geojson, vertex_count FROM day_geometry WHERE day = ?1 AND level = ?2",
            params![day, level],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?)
}

/// Removes every level of `day`; returns the number of rows removed.
pub fn clear_day(conn: &Connection, day: &str) -> Result<usize, StoreError> {
    Ok(conn.execute("DELETE FROM day_geometry WHERE day = ?1", params![day])?)
}
