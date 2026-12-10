-- trackex hub schema, migration 19: every day build loads the purged runs that touch its time span
-- (issue #270), which scanned the whole purged_run table. Index the runs by start time; the index
-- also holds the end time and install, so the lookup reads only the index. No rows change, so the
-- logical history digests as before; rerunning it changes nothing.
CREATE INDEX IF NOT EXISTS purged_run_by_from ON purged_run (from_ms, to_ms);
