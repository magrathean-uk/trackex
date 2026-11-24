-- trackex hub schema, migration 7: line boxes beside the cached day geometry (v1.1 route tiles).
--
-- `day_line_boxes` holds, per day and level, one 48-byte record per line of the `day_geometry`
-- text, in its order: the line's box `[min lon, min lat, max lon, max lat]` and mean speed as
-- little-endian f64 (NaN for none), then the byte range of its coordinate array in the text as
-- two little-endian u32. A tile read decides from these records alone which lines can reach the
-- tile and parses only those, so a day with no line near the tile is never parsed. The geometry is
-- written and cleared together with its boxes; the rows built before this migration have none, so
-- they are dropped here and the background warmer builds them again (generations stay, so no
-- validator moves).
CREATE TABLE day_line_boxes (
    day TEXT NOT NULL,
    level INTEGER NOT NULL CHECK (level BETWEEN 0 AND 3),
    boxes BLOB NOT NULL,
    PRIMARY KEY (day, level)
) STRICT, WITHOUT ROWID;

DELETE FROM day_geometry;
