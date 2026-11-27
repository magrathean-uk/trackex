-- trackex hub schema, migration 10: a storage budget for the stored route tiles (issue #128).
--
-- Browsing kept every new tile key for good, so the cache, and every snapshot of the database,
-- grew with each pan and zoom although no history changed. A put now takes the oldest stored
-- tiles out once the cache holds more than its row or byte budget (`store::tiles`), so the
-- cache stays within a bound however much is browsed. Any tile can be built again from the day
-- geometry, so an evicted one only costs its next read a build.
--
-- `stored` orders the tiles by when they were last put (first in, first out); reads never write.
-- `tile_cache_state` holds the cache's row and byte totals, kept by triggers, so a put checks the
-- budget from one row instead of a scan, and the sequence `stored` is taken from.
ALTER TABLE tiles ADD COLUMN stored INTEGER NOT NULL DEFAULT 0;

CREATE INDEX tiles_by_stored ON tiles (stored);

-- An empty tile is no longer stored (a tile with a box in reach but nothing drawn): it holds no
-- work worth keeping, and a build of it stops at the line boxes or the tile work budget.
DELETE FROM tiles WHERE length(payload) <= 8;

CREATE TABLE tile_cache_state (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    tile_rows INTEGER NOT NULL,
    tile_bytes INTEGER NOT NULL,
    last_stored INTEGER NOT NULL
) STRICT;

INSERT INTO tile_cache_state (id, tile_rows, tile_bytes, last_stored)
SELECT 1, count(*), coalesce(sum(length(payload)), 0), 0 FROM tiles;

CREATE TRIGGER tiles_budget_insert AFTER INSERT ON tiles
BEGIN
    UPDATE tile_cache_state
    SET tile_rows = tile_rows + 1, tile_bytes = tile_bytes + length(NEW.payload);
END;

CREATE TRIGGER tiles_budget_update AFTER UPDATE OF payload ON tiles
BEGIN
    UPDATE tile_cache_state
    SET tile_bytes = tile_bytes - length(OLD.payload) + length(NEW.payload);
END;

CREATE TRIGGER tiles_budget_delete AFTER DELETE ON tiles
BEGIN
    UPDATE tile_cache_state
    SET tile_rows = tile_rows - 1, tile_bytes = tile_bytes - length(OLD.payload);
END;
