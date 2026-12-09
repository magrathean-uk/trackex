-- trackex hub schema, migration 15: an area purge keeps no circle, so a late fix outside it could
-- still be joined across the cleared area (issue #270). Each purge records, per install, the time
-- span of every run of points it removed (first to last removed time, no coordinates), and every
-- drawn edge of that install whose end times touch or span one is broken, whenever its points
-- arrive. Purges made before this migration left no runs and cannot be recovered. The table
-- starts empty, so no cache changes; rerunning it changes nothing.
CREATE TABLE IF NOT EXISTS purged_run (
    device_id TEXT NOT NULL,
    from_ms INTEGER NOT NULL,
    to_ms INTEGER NOT NULL,
    PRIMARY KEY (device_id, from_ms, to_ms)
) STRICT, WITHOUT ROWID;
