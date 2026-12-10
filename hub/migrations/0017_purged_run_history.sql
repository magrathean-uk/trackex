-- trackex hub schema, migration 17: purged runs (migration 15) are now part of the witnessed
-- logical history of a managed hub, like Watch privacy-gap markers, so every change to them
-- advances the history change counter of migration 13 and a cached history proof is not reused
-- after one. No row changes; rerunning it changes nothing.
CREATE TRIGGER IF NOT EXISTS history_changes_purged_run_insert AFTER INSERT ON purged_run
BEGIN
    UPDATE history_changes SET changes = changes + 1 WHERE singleton = 1;
END;

CREATE TRIGGER IF NOT EXISTS history_changes_purged_run_update AFTER UPDATE ON purged_run
BEGIN
    UPDATE history_changes SET changes = changes + 1 WHERE singleton = 1;
END;

CREATE TRIGGER IF NOT EXISTS history_changes_purged_run_delete AFTER DELETE ON purged_run
BEGIN
    UPDATE history_changes SET changes = changes + 1 WHERE singleton = 1;
END;
