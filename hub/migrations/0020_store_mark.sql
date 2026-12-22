-- trackex hub schema, migration 20: the mark a phone uses to notice that this database is no longer the one
-- it saw confirm a deletion (issue #216). `instance` is made once, here, so it survives restarts and
-- backups of this database; a snapshot from before this migration migrates again and gets a new one.
-- `deletions` counts every key recorded in `deleted_keys` (a day or area delete, an import undo), so it never
-- falls while this database lives and is lower in an older copy of it. It is not part of the digested history.
-- Written idempotently so a fixture that rewinds `user_version` can migrate again.
CREATE TABLE IF NOT EXISTS store_mark (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    instance TEXT NOT NULL CHECK (length(instance) = 32),
    deletions INTEGER NOT NULL CHECK (deletions >= 0)
) STRICT;

INSERT OR IGNORE INTO store_mark (singleton, instance, deletions)
VALUES (1, lower(hex(randomblob(16))), 0);

CREATE TRIGGER IF NOT EXISTS store_mark_deleted_keys_insert AFTER INSERT ON deleted_keys
BEGIN
    UPDATE store_mark SET deletions = deletions + 1 WHERE singleton = 1;
END;
