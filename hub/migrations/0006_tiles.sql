-- trackex hub schema, migration 6: route tiles for the all-time map at scale (v1.1).
--
-- `day_bounds` is an R*Tree of the bounding box, in degrees, of every stored point of each local
-- day (`id` is the day's Julian day number, `day` its date). The day geometry is a subset of the
-- points, so the box holds every vertex of every level; R*Tree rounds boxes outward. The insert
-- and update triggers widen a day's box as points arrive, so a read never takes bounds; the deletion paths
-- take the box again from the remaining points (`store::tiles::retake_bounds`). A tile finds the
-- days whose box touches it through the tree, without reading every day.
CREATE VIRTUAL TABLE day_bounds USING rtree(id, min_lon, max_lon, min_lat, max_lat, +day TEXT);

INSERT INTO day_bounds (id, min_lon, max_lon, min_lat, max_lat, day)
SELECT CAST(julianday(day) AS INTEGER), min(lon), max(lon), min(lat), max(lat), day
FROM points GROUP BY day;

CREATE TRIGGER points_bounds_insert AFTER INSERT ON points
BEGIN
    INSERT OR REPLACE INTO day_bounds (id, min_lon, max_lon, min_lat, max_lat, day)
    SELECT k.id, min(coalesce(b.min_lon, NEW.lon), NEW.lon), max(coalesce(b.max_lon, NEW.lon), NEW.lon),
        min(coalesce(b.min_lat, NEW.lat), NEW.lat), max(coalesce(b.max_lat, NEW.lat), NEW.lat), NEW.day
    FROM (SELECT CAST(julianday(NEW.day) AS INTEGER) AS id) k
    LEFT JOIN day_bounds b ON b.id = k.id
    WHERE b.id IS NULL OR NEW.lon < b.min_lon OR NEW.lon > b.max_lon
        OR NEW.lat < b.min_lat OR NEW.lat > b.max_lat;
END;

CREATE TRIGGER points_bounds_update AFTER UPDATE OF day, lat, lon ON points
BEGIN
    INSERT OR REPLACE INTO day_bounds (id, min_lon, max_lon, min_lat, max_lat, day)
    SELECT k.id, min(coalesce(b.min_lon, NEW.lon), NEW.lon), max(coalesce(b.max_lon, NEW.lon), NEW.lon),
        min(coalesce(b.min_lat, NEW.lat), NEW.lat), max(coalesce(b.max_lat, NEW.lat), NEW.lat), NEW.day
    FROM (SELECT CAST(julianday(NEW.day) AS INTEGER) AS id) k
    LEFT JOIN day_bounds b ON b.id = k.id
    WHERE b.id IS NULL OR NEW.lon < b.min_lon OR NEW.lon > b.max_lon
        OR NEW.lat < b.min_lat OR NEW.lat > b.max_lat;
END;

-- One built tile: its payload and the validator it was built at, a hash of the zoom, position,
-- payload format and every (day, generation) whose box touches the tile. A read recomputes the
-- validator from `day_bounds` and `day_index` alone, so a 304 or a current tile never builds.
-- Clearing a day's geometry (ingest, deletion, a tombstone) also deletes every tile its box
-- touches, so a deleted day leaves no trace in any stored tile.
CREATE TABLE tiles (
    z INTEGER NOT NULL CHECK (z BETWEEN 0 AND 30),
    x INTEGER NOT NULL CHECK (x >= 0),
    y INTEGER NOT NULL CHECK (y >= 0),
    etag TEXT NOT NULL,
    payload BLOB NOT NULL,
    PRIMARY KEY (z, x, y)
) STRICT, WITHOUT ROWID;
