-- trackex hub schema, migration 8: the maintained counters behind `GET /v1/tiles/summary`, so its
-- validator and a 304 cost one row read instead of a scan of the day index and the R*Tree.
--
-- `tile_summary_state` is one row of three counters that only rise:
--   `data_revision`     every change of `day_index` (an insert, update or deletion of a day row,
--                       which every insert, update or deletion of a point makes through the
--                       migration 3 triggers); the warmer building geometry never moves it.
--   `geometry_revision` every change of `day_geometry` (a build, a rebuild or a clear).
--   `deletions`         every point removed from `points` (a day deletion, an area purge or a
--                       delete-keys undo), the sequence a client compares to see that something
--                       it may have cached is gone.
-- Triggers keep them, so every writer is covered. The counters start at 0 on an existing database:
-- the summary validator only has to differ from the one before this migration, and it does
-- (`summary|v2|` is a new format).
CREATE TABLE tile_summary_state (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    data_revision INTEGER NOT NULL,
    geometry_revision INTEGER NOT NULL,
    deletions INTEGER NOT NULL
) STRICT;

INSERT INTO tile_summary_state (id, data_revision, geometry_revision, deletions) VALUES (1, 0, 0, 0);

CREATE TRIGGER day_index_revision_insert AFTER INSERT ON day_index
BEGIN
    UPDATE tile_summary_state SET data_revision = data_revision + 1;
END;

CREATE TRIGGER day_index_revision_update AFTER UPDATE ON day_index
BEGIN
    UPDATE tile_summary_state SET data_revision = data_revision + 1;
END;

CREATE TRIGGER day_index_revision_delete AFTER DELETE ON day_index
BEGIN
    UPDATE tile_summary_state SET data_revision = data_revision + 1;
END;

CREATE TRIGGER day_geometry_revision_insert AFTER INSERT ON day_geometry
BEGIN
    UPDATE tile_summary_state SET geometry_revision = geometry_revision + 1;
END;

CREATE TRIGGER day_geometry_revision_update AFTER UPDATE ON day_geometry
BEGIN
    UPDATE tile_summary_state SET geometry_revision = geometry_revision + 1;
END;

CREATE TRIGGER day_geometry_revision_delete AFTER DELETE ON day_geometry
BEGIN
    UPDATE tile_summary_state SET geometry_revision = geometry_revision + 1;
END;

CREATE TRIGGER points_deletion_count AFTER DELETE ON points
BEGIN
    UPDATE tile_summary_state SET deletions = deletions + 1;
END;
