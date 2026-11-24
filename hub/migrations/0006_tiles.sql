-- trackex hub schema, migration 6: route tiles for the all-time map at scale (v1.1).
--
-- `day_bounds` is an R*Tree of boxes, in degrees, around the stored points of each local day, one
-- box per day and 1/8-degree cell of the points (a run of a track): `id` is the day's Julian day
-- number times 2^24 plus the cell number, `day` the date. Each box is the cell's points widened by
-- 0.05 degrees of latitude and the longitude that 5 km spans 0.05 degrees further from the equator
-- (0.6 degrees from 80 degrees up to 85.1), so it holds every drawn segment that starts or ends at
-- one of those points: a drawn segment is at most 5 km long (`geo::tiles`) and lies inside the box
-- of its two endpoints. A point 85.1 degrees or more from the equator has no box: every segment
-- from it lies wholly beyond the 85.05-degree edge of the map, which the tiles do not draw. A tile then finds only the days with a track near it, not every day whose overall box
-- spans it. R*Tree rounds boxes outward. The insert and update triggers widen a box as points
-- arrive, so a read never takes bounds; the deletion paths take a day's boxes again from its
-- remaining points (`store::tiles::retake_bounds`), finding them by id range in the
-- `day_bounds_rowid` shadow table.
CREATE VIRTUAL TABLE day_bounds USING rtree(id, min_lon, max_lon, min_lat, max_lat, +day TEXT);

INSERT INTO day_bounds (id, min_lon, max_lon, min_lat, max_lat, day)
SELECT id, min(lon - d), max(lon + d), min(lat) - 0.05, max(lat) + 0.05, day
FROM (
    SELECT day, lat, lon,
        CAST(julianday(day) AS INTEGER) * 16777216
            + ((CAST(lat * 8 AS INTEGER) - (lat * 8 < CAST(lat * 8 AS INTEGER))) + 720) * 2881
            + ((CAST(lon * 8 AS INTEGER) - (lon * 8 < CAST(lon * 8 AS INTEGER))) + 1440) AS id,
        CASE WHEN abs(lat) < 45 THEN 0.07 WHEN abs(lat) < 60 THEN 0.1 WHEN abs(lat) < 70 THEN 0.14
            WHEN abs(lat) < 80 THEN 0.27 ELSE 0.6 END AS d
    FROM points
    WHERE abs(lat) < 85.1
)
GROUP BY id;

CREATE TRIGGER points_bounds_insert AFTER INSERT ON points
BEGIN
    INSERT OR REPLACE INTO day_bounds (id, min_lon, max_lon, min_lat, max_lat, day)
    SELECT k.id, min(coalesce(b.min_lon, k.lo), k.lo), max(coalesce(b.max_lon, k.hi), k.hi),
        min(coalesce(b.min_lat, k.la), k.la), max(coalesce(b.max_lat, k.ha), k.ha), NEW.day
    FROM (SELECT CAST(julianday(NEW.day) AS INTEGER) * 16777216
            + ((CAST(NEW.lat * 8 AS INTEGER) - (NEW.lat * 8 < CAST(NEW.lat * 8 AS INTEGER))) + 720) * 2881
            + ((CAST(NEW.lon * 8 AS INTEGER) - (NEW.lon * 8 < CAST(NEW.lon * 8 AS INTEGER))) + 1440) AS id,
        NEW.lon - p.d AS lo, NEW.lon + p.d AS hi, NEW.lat - 0.05 AS la, NEW.lat + 0.05 AS ha
        FROM (SELECT CASE WHEN abs(NEW.lat) < 45 THEN 0.07 WHEN abs(NEW.lat) < 60 THEN 0.1 WHEN abs(NEW.lat) < 70 THEN 0.14
            WHEN abs(NEW.lat) < 80 THEN 0.27 ELSE 0.6 END AS d) p) k
    LEFT JOIN day_bounds b ON b.id = k.id
    WHERE abs(NEW.lat) < 85.1 AND (b.id IS NULL OR k.lo < b.min_lon OR k.hi > b.max_lon
        OR k.la < b.min_lat OR k.ha > b.max_lat);
END;

CREATE TRIGGER points_bounds_update AFTER UPDATE OF day, lat, lon ON points
BEGIN
    INSERT OR REPLACE INTO day_bounds (id, min_lon, max_lon, min_lat, max_lat, day)
    SELECT k.id, min(coalesce(b.min_lon, k.lo), k.lo), max(coalesce(b.max_lon, k.hi), k.hi),
        min(coalesce(b.min_lat, k.la), k.la), max(coalesce(b.max_lat, k.ha), k.ha), NEW.day
    FROM (SELECT CAST(julianday(NEW.day) AS INTEGER) * 16777216
            + ((CAST(NEW.lat * 8 AS INTEGER) - (NEW.lat * 8 < CAST(NEW.lat * 8 AS INTEGER))) + 720) * 2881
            + ((CAST(NEW.lon * 8 AS INTEGER) - (NEW.lon * 8 < CAST(NEW.lon * 8 AS INTEGER))) + 1440) AS id,
        NEW.lon - p.d AS lo, NEW.lon + p.d AS hi, NEW.lat - 0.05 AS la, NEW.lat + 0.05 AS ha
        FROM (SELECT CASE WHEN abs(NEW.lat) < 45 THEN 0.07 WHEN abs(NEW.lat) < 60 THEN 0.1 WHEN abs(NEW.lat) < 70 THEN 0.14
            WHEN abs(NEW.lat) < 80 THEN 0.27 ELSE 0.6 END AS d) p) k
    LEFT JOIN day_bounds b ON b.id = k.id
    WHERE abs(NEW.lat) < 85.1 AND (b.id IS NULL OR k.lo < b.min_lon OR k.hi > b.max_lon
        OR k.la < b.min_lat OR k.ha > b.max_lat);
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
