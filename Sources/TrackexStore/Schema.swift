import GRDB

// The phone store's numbered migrations are immutable once released; append schema changes.
enum Schema {
    static let zoneRecordsMigration = "0016-zone-records"

    static let migrationIdentifiers = [
        "0001-points", "0002-markers", "0003-zones", "0004-outbox", "0005-tombstones",
        "0006-watch-ack", "0007-filter-state", "0008-imports", "0009-outbox-acks",
        "0010-watch-held", "0011-outbox-split", "0012-outbox-order", "0013-outbox-unverified",
        "0014-outbox-held-by-delete", "0015-import-undo", "0016-zone-records", "0017-watch-committed",
        "0018-point-watch-install", "0019-point-upload-withdrawn", "0020-outbox-handed-off",
        "0021-outbox-landing-window", "0022-watch-point-identity", "0023-area-delete-holds",
        "0024-recovery-deletes", "0025-watch-privacy-gaps", "0026-managed-input", "0027-delete-own-operations",
        "0028-hub-store-mark", "0029-import-progress", "0030-outbox-indexes", deletionEvidenceMigration,
        landingIndexMigration
    ]

    static var migrator: DatabaseMigrator { migrator(upgrading: false) }

    /// `PRAGMA application_id` of a store that got its first migration from a build that knows `0016-zone-records`.
    private static let createdHere = 0x7472_6b78

    /// The migrator for the store about to be opened. Each migration commits by itself, so a first install cut off
    /// before `0016-zone-records` leaves the same tables as an empty store of a build from before it, and must still
    /// wait for its zones. The mark written before the first migration tells the two apart.
    static func migrator(opening writer: any DatabaseWriter) throws -> DatabaseMigrator {
        let applied = try writer.read { db in try migrator.appliedMigrations(db) }
        if applied.isEmpty {
            try writer.write { db in try db.execute(sql: "PRAGMA application_id = \(createdHere)") }
            return migrator(upgrading: false)
        }
        guard !applied.contains(zoneRecordsMigration) else { return migrator(upgrading: false) }
        let mark = try writer.read { db in try Int.fetchOne(db, sql: "PRAGMA application_id") }
        return migrator(upgrading: mark != createdHere)
    }

    /// `upgrading`: the store already had migrations applied, so the zone records migration never marks it as
    /// created empty, in the same transaction (an interruption after it cannot leave an upgraded store looking fresh).
    static func migrator(upgrading: Bool) -> DatabaseMigrator {
        var m = DatabaseMigrator()
        registerPointMigrations(&m)
        registerOutboxAndTombstoneMigrations(&m)
        registerWatchAndOutboxMigrations(&m)
        registerOutboxOrderMigrations(&m)
        registerImportMigration(&m)
        m.registerMigration(zoneRecordsMigration) { db in
            // Per-zone versions for the Keychain snapshot (DEC-055, DEC-061): every save and remove raises the
            // zone's own version, and a removed zone leaves a small tombstone so a deletion is never undone by an
            // older copy. Zones already stored start at version 1. Renamed from `0016-zone-meta` (DEC-062), which
            // test builds recorded with either an older table or these columns, so every step checks first.
            let columns = Set(try db.columns(in: "zone").map(\.name))
            if !columns.contains("version") {
                try db.execute(sql: "ALTER TABLE zone ADD COLUMN version INTEGER NOT NULL DEFAULT 1")
            }
            if !columns.contains("modified_ms") {
                try db.execute(sql: "ALTER TABLE zone ADD COLUMN modified_ms INTEGER NOT NULL DEFAULT 0")
            }
            // `created_empty`: this store held no point, zone or outbox row when it got here, and was not an upgrade
            // (`upgrading`, decided by `PhoneStore` before it migrates), so only a fresh install waits for its zones.
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS zone_tombstone (
                    id TEXT PRIMARY KEY,
                    version INTEGER NOT NULL,
                    modified_ms INTEGER NOT NULL
                );
                DROP TABLE IF EXISTS zone_meta;
                CREATE TABLE zone_restore (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    created_empty INTEGER NOT NULL
                );
                INSERT INTO zone_restore (id, created_empty) SELECT 1,
                    NOT EXISTS (SELECT 1 FROM point) AND NOT EXISTS (SELECT 1 FROM zone)
                    AND NOT EXISTS (SELECT 1 FROM outbox_operation) AND ? = 0;
                """, arguments: [upgrading ? 1 : 0])
        }
        registerWatchInstallMigrations(&m)
        registerOutboxMigrations(&m)
        registerIdentityAndPurgeMigrations(&m)
        registerRecoveryDeleteMigration(&m)
        registerWatchPrivacyGapMigration(&m)
        registerManagedInputMigration(&m)
        m.registerMigration("0027-delete-own-operations") { db in
            try db.execute(sql: """
                ALTER TABLE recovery_delete ADD COLUMN own_sealed INTEGER NOT NULL DEFAULT 1;
                CREATE TABLE recovery_delete_own (
                    operation_id INTEGER NOT NULL REFERENCES recovery_delete(operation_id) ON DELETE CASCADE,
                    input_id TEXT NOT NULL, PRIMARY KEY (operation_id, input_id)
                ) WITHOUT ROWID;
                """)
        }
        registerHubStoreMarkMigration(&m)
        registerImportProgressMigration(&m)
        registerOutboxIndexMigration(&m)
        registerEvidenceAndLandingMigrations(&m)
        return m
    }
}

extension Schema {
    private static func registerIdentityAndPurgeMigrations(_ m: inout DatabaseMigrator) {
        m.registerMigration("0022-watch-point-identity") { db in
            // GRDB defers foreign-key checks while rebuilding, then validates before committing.
            let sequence = try Int64.fetchOne(db, sql: "SELECT seq FROM sqlite_sequence WHERE name = 'point'")
            try db.execute(sql: """
                CREATE TABLE point_new (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    t_ms INTEGER NOT NULL, utc_offset_min INTEGER NOT NULL, day TEXT NOT NULL,
                    lat REAL NOT NULL, lon REAL NOT NULL, altitude REAL,
                    horizontal_accuracy REAL NOT NULL, speed REAL NOT NULL, course REAL NOT NULL,
                    source TEXT NOT NULL, event TEXT, synthetic INTEGER NOT NULL,
                    break_before INTEGER NOT NULL, keep INTEGER NOT NULL, import_id INTEGER,
                    watch_install TEXT, upload_withdrawn INTEGER NOT NULL DEFAULT 0
                );
                INSERT INTO point_new (
                    id, t_ms, utc_offset_min, day, lat, lon, altitude, horizontal_accuracy, speed, course,
                    source, event, synthetic, break_before, keep, import_id, watch_install, upload_withdrawn
                )
                SELECT id, t_ms, utc_offset_min, day, lat, lon, altitude, horizontal_accuracy, speed, course,
                       source, event, synthetic, break_before, keep, import_id, watch_install, upload_withdrawn
                FROM point;
                DROP TABLE point;
                ALTER TABLE point_new RENAME TO point;
                CREATE INDEX point_day ON point(day);
                CREATE INDEX point_lat_lon ON point(lat, lon);
                CREATE INDEX point_import ON point(import_id) WHERE import_id IS NOT NULL;
                CREATE INDEX point_time_source ON point(t_ms, source);
                CREATE UNIQUE INDEX point_identity_unknown ON point(t_ms, source)
                    WHERE source != 'watch' OR watch_install IS NULL;
                CREATE UNIQUE INDEX point_identity_watch ON point(t_ms, source, watch_install)
                    WHERE source = 'watch' AND watch_install IS NOT NULL;
                """)
            if let sequence {
                try db.execute(sql: "UPDATE sqlite_sequence SET seq = MAX(seq, ?) WHERE name = 'point'", arguments: [sequence])
                try db.execute(sql: """
                    INSERT INTO sqlite_sequence (name, seq) SELECT 'point', ?
                    WHERE NOT EXISTS (SELECT 1 FROM sqlite_sequence WHERE name = 'point')
                    """, arguments: [sequence])
            }
        }
        m.registerMigration("0023-area-delete-holds") { db in
            try db.execute(sql: """
                CREATE TABLE area_delete_hold (
                    point_id INTEGER NOT NULL REFERENCES pending_upload(point_id) ON DELETE CASCADE,
                    operation_id INTEGER NOT NULL, removed_gap INTEGER NOT NULL CHECK (removed_gap IN (0, 1)),
                    PRIMARY KEY (point_id, operation_id)
                ) WITHOUT ROWID;
                CREATE INDEX area_delete_hold_operation ON area_delete_hold(operation_id);
                INSERT INTO area_delete_hold (point_id, operation_id, removed_gap)
                SELECT point_id, held_by, 1 FROM pending_upload WHERE held_by IS NOT NULL;
                """)
        }
    }

    private static func registerRecoveryDeleteMigration(_ m: inout DatabaseMigrator) {
        m.registerMigration("0024-recovery-deletes") { db in
            try db.execute(sql: """
                CREATE TABLE recovery_delete (
                    operation_id INTEGER PRIMARY KEY REFERENCES outbox_operation(id) ON DELETE CASCADE,
                    receipt_id TEXT NOT NULL UNIQUE, recovery_id TEXT NOT NULL,
                    generation INTEGER NOT NULL, revision INTEGER NOT NULL
                );
                """)
        }
    }
}

extension Schema {
    /// From 0020 on: the outbox handoff and deletion ordering of review round 2.
    static func registerOutboxMigrations(_ m: inout DatabaseMigrator) {
        m.registerMigration("0020-outbox-handed-off") { db in
            // Set while a transport holds the batch (round 4 blocker 1): from its task's submission until it finishes
            // without the hub confirming. A batch in flight but not handed off still loses a fix a zone write covers.
            // An earlier build's batch left in flight is not handed off: the first flush marks the ones a live
            // background task still holds (`settleHandoffs`).
            try db.execute(sql: """
                ALTER TABLE outbox_operation ADD COLUMN handed_off INTEGER NOT NULL DEFAULT 0;
                UPDATE outbox_operation SET handed_off = 1 WHERE state = 'acknowledged';
                """)
        }
        m.registerMigration("0021-outbox-landing-window") { db in
            // Until when a request a transport sent for this batch, and that ended without the hub confirming it, may
            // still land (#91): a delete queued behind the batch is confirmed only by a reply received after it. A batch
            // an earlier build left in flight may already be on its way: -1 opens its window at the first start
            // (`PhoneStore.openLegacyWindows`), on the store's clock (review round 2, blocker 3).
            try db.execute(sql: """
                ALTER TABLE outbox_operation ADD COLUMN landing_until_ms INTEGER;
                UPDATE outbox_operation SET landing_until_ms = -1 WHERE kind = 'batch' AND state = 'in_flight';
                """)
        }
    }
}
