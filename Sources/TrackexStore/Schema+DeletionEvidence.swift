import GRDB

extension Schema {
    static let deletionEvidenceMigration = "0031-deletion-evidence"

    static func registerDeletionEvidenceMigration(_ m: inout DatabaseMigrator) {
        m.registerMigration(deletionEvidenceMigration) { db in
            // no_cutoff: the owner deleted a day that had not begun anywhere, so the hub delete carries no `before_ms`
            // on purpose. A NULL `resend_before_ms` without it is a delete an earlier build queued.
            try db.execute(sql: "ALTER TABLE outbox_operation ADD COLUMN no_cutoff INTEGER NOT NULL DEFAULT 0")
            // The keys of removed fixes their tombstone does not cover, being timed at or after the deletion (a clock
            // that runs ahead). No position. A Watch that goes on as a new install sends such a fix again, so the key
            // leaves the install out. A rebuild of `point` must create the trigger again.
            try db.execute(sql: """
                CREATE TABLE deleted_fix (
                    t_ms INTEGER NOT NULL,
                    source TEXT NOT NULL,
                    day TEXT NOT NULL,
                    area INTEGER NOT NULL CHECK (area IN (0, 1)),
                    PRIMARY KEY (t_ms, source, day)
                ) WITHOUT ROWID;
                CREATE TRIGGER deleted_fix_stays_out BEFORE INSERT ON point
                WHEN EXISTS (SELECT 1 FROM deleted_fix WHERE t_ms = NEW.t_ms AND source = NEW.source AND day = NEW.day)
                BEGIN
                    INSERT OR IGNORE INTO watch_privacy_gap (watch_install, after_ms)
                    SELECT NEW.watch_install, NEW.t_ms FROM deleted_fix
                    WHERE t_ms = NEW.t_ms AND source = NEW.source AND day = NEW.day AND area = 1
                        AND NEW.source = 'watch' AND NEW.watch_install IS NOT NULL;
                    SELECT RAISE(IGNORE);
                END;
                """)
        }
    }
}
