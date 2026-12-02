-- trackex hub schema, migration 13: a counter every change to the logically digested history
-- (`points`, `deleted_keys`, `watch_privacy_gap`) advances, kept by triggers so every writer on
-- any connection is covered. A managed hub reuses a cached history proof only while this counter,
-- SQLite's schema cookie and these exact triggers are unchanged; anything else forces a full
-- proof. The counter itself is not part of the digest. Written idempotently so a fixture that
-- rewinds `user_version` can migrate again.
CREATE TABLE IF NOT EXISTS history_changes (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    changes INTEGER NOT NULL
) STRICT;

INSERT OR IGNORE INTO history_changes (singleton, changes) VALUES (1, 0);

CREATE TRIGGER IF NOT EXISTS history_changes_points_insert AFTER INSERT ON points
BEGIN
    UPDATE history_changes SET changes = changes + 1 WHERE singleton = 1;
END;

CREATE TRIGGER IF NOT EXISTS history_changes_points_update AFTER UPDATE ON points
BEGIN
    UPDATE history_changes SET changes = changes + 1 WHERE singleton = 1;
END;

CREATE TRIGGER IF NOT EXISTS history_changes_points_delete AFTER DELETE ON points
BEGIN
    UPDATE history_changes SET changes = changes + 1 WHERE singleton = 1;
END;

CREATE TRIGGER IF NOT EXISTS history_changes_deleted_keys_insert AFTER INSERT ON deleted_keys
BEGIN
    UPDATE history_changes SET changes = changes + 1 WHERE singleton = 1;
END;

CREATE TRIGGER IF NOT EXISTS history_changes_deleted_keys_update AFTER UPDATE ON deleted_keys
BEGIN
    UPDATE history_changes SET changes = changes + 1 WHERE singleton = 1;
END;

CREATE TRIGGER IF NOT EXISTS history_changes_deleted_keys_delete AFTER DELETE ON deleted_keys
BEGIN
    UPDATE history_changes SET changes = changes + 1 WHERE singleton = 1;
END;

CREATE TRIGGER IF NOT EXISTS history_changes_watch_privacy_gap_insert AFTER INSERT ON watch_privacy_gap
BEGIN
    UPDATE history_changes SET changes = changes + 1 WHERE singleton = 1;
END;

CREATE TRIGGER IF NOT EXISTS history_changes_watch_privacy_gap_update AFTER UPDATE ON watch_privacy_gap
BEGIN
    UPDATE history_changes SET changes = changes + 1 WHERE singleton = 1;
END;

CREATE TRIGGER IF NOT EXISTS history_changes_watch_privacy_gap_delete AFTER DELETE ON watch_privacy_gap
BEGIN
    UPDATE history_changes SET changes = changes + 1 WHERE singleton = 1;
END;
