-- trackex hub schema, migration 6: route tiles for the all-time map at scale (v1.1).
--
-- `day_bounds` holds, per local day with a line, the Web Mercator bounds (normalised to 0..1, x
-- east, y south) of every vertex of its cached geometry at all four levels, and the day's
-- generation when they were taken. A day whose generation in `day_index` differs, or that has no
-- row, is stale and its bounds are taken again before a tile is answered. All four bounds are NULL
-- for a day with points but no line. The bounds find the tiles a day touches at any zoom.
CREATE TABLE day_bounds (
    day TEXT PRIMARY KEY NOT NULL,
    generation INTEGER NOT NULL CHECK (generation >= 0),
    min_x REAL,
    min_y REAL,
    max_x REAL,
    max_y REAL,
    CHECK ((min_x IS NULL) = (max_y IS NULL))
) STRICT, WITHOUT ROWID;

-- One built tile: its payload and the validator it was built at, a hash of the zoom, position,
-- payload format and every (day, generation) whose bounds touch the tile. A read recomputes the
-- validator from `day_bounds` and `day_index` alone, so a 304 or a current tile never rebuilds.
-- Clearing a day's geometry (ingest, deletion, a tombstone) also deletes every tile its bounds
-- touch, so a deleted day leaves no trace in any stored tile.
CREATE TABLE tiles (
    z INTEGER NOT NULL CHECK (z BETWEEN 0 AND 30),
    x INTEGER NOT NULL CHECK (x >= 0),
    y INTEGER NOT NULL CHECK (y >= 0),
    etag TEXT NOT NULL,
    payload BLOB NOT NULL,
    PRIMARY KEY (z, x, y)
) STRICT, WITHOUT ROWID;
