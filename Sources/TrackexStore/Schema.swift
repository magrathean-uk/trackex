import GRDB

/// The phone store's numbered migrations. A migration is never edited once released; a schema
/// change is a new numbered migration appended at the end.
enum Schema {
    static let zoneRecordsMigration = "0016-zone-records"

    static let migrationIdentifiers = [
        "0001-points", "0002-markers", "0003-zones", "0004-outbox", "0005-tombstones",
        "0006-watch-ack", "0007-filter-state", "0008-imports", "0009-outbox-acks",
        "0010-watch-held", "0011-outbox-split", "0012-outbox-order", "0013-outbox-unverified",
        "0014-outbox-held-by-delete", "0015-import-undo", "0016-zone-records", "0017-watch-committed",
        "0018-point-watch-install", "0019-point-upload-withdrawn", "0020-outbox-handed-off",
        "0021-outbox-landing-window", "0022-watch-point-identity", "0023-area-delete-holds",
        "0024-recovery-deletes", "0025-watch-privacy-gaps", "0026-managed-input"
    ]

    static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        m.registerMigration("0001-points") { db in
            // One row per stored point. The idempotency key on the phone is (timestamp, source):
            // every upload carries the same device_id, the phone's installID.
            try db.execute(sql: """
                CREATE TABLE point (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    t_ms INTEGER NOT NULL,
                    utc_offset_min INTEGER NOT NULL,
                    day TEXT NOT NULL,
                    lat REAL NOT NULL,
                    lon REAL NOT NULL,
                    altitude REAL,
                    horizontal_accuracy REAL NOT NULL,
                    speed REAL NOT NULL,
                    course REAL NOT NULL,
                    source TEXT NOT NULL,
                    event TEXT,
                    synthetic INTEGER NOT NULL,
                    break_before INTEGER NOT NULL,
                    keep INTEGER NOT NULL,
                    UNIQUE (t_ms, source)
                );
                CREATE INDEX point_day ON point(day);
                CREATE INDEX point_lat_lon ON point(lat, lon);
                """)
        }
        m.registerMigration("0002-markers") { db in
            try db.execute(sql: """
                CREATE TABLE marker (
                    point_id INTEGER PRIMARY KEY REFERENCES point(id) ON DELETE CASCADE,
                    event TEXT NOT NULL CHECK (event IN ('arrived', 'left'))
                );
                """)
        }
        m.registerMigration("0003-zones") { db in
            try db.execute(sql: """
                CREATE TABLE zone (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    lat REAL NOT NULL,
                    lon REAL NOT NULL,
                    radius_m REAL NOT NULL CHECK (radius_m BETWEEN 10 AND 5000)
                );
                """)
        }
        m.registerMigration("0004-outbox") { db in
            // One FIFO of operations ordered by id; AUTOINCREMENT never reuses an id.
            try db.execute(sql: """
                CREATE TABLE outbox_operation (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    kind TEXT NOT NULL CHECK (kind IN ('batch', 'delete')),
                    state TEXT NOT NULL DEFAULT 'queued'
                        CHECK (state IN ('queued', 'in_flight', 'acknowledged', 'quarantined')),
                    created_ms INTEGER NOT NULL,
                    delete_day TEXT,
                    delete_lat REAL,
                    delete_lon REAL,
                    delete_radius_m REAL,
                    local_deleted INTEGER,
                    hub_deleted INTEGER,
                    error_code TEXT
                );
                CREATE TABLE pending_upload (
                    point_id INTEGER PRIMARY KEY REFERENCES point(id) ON DELETE CASCADE,
                    batch_id INTEGER REFERENCES outbox_operation(id) ON DELETE RESTRICT
                );
                CREATE INDEX pending_upload_batch ON pending_upload(batch_id);
                """)
        }
        m.registerMigration("0005-tombstones") { db in
            try db.execute(sql: """
                CREATE TABLE tombstone (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    kind TEXT NOT NULL CHECK (kind IN ('day', 'area')),
                    day TEXT,
                    lat REAL,
                    lon REAL,
                    radius_m REAL,
                    deleted_ms INTEGER NOT NULL,
                    operation_id INTEGER REFERENCES outbox_operation(id) ON DELETE SET NULL,
                    CHECK ((kind = 'day' AND day IS NOT NULL)
                        OR (kind = 'area' AND lat IS NOT NULL AND lon IS NOT NULL AND radius_m IS NOT NULL))
                );
                """)
        }
        m.registerMigration("0006-watch-ack") { db in
            // watch_batch holds recorded sequences above acked_seq (the gap side); rows at or below
            // acked_seq are pruned because acked_seq alone identifies them as committed.
            try db.execute(sql: """
                CREATE TABLE watch_ack (
                    install_id TEXT PRIMARY KEY,
                    acked_seq INTEGER NOT NULL CHECK (acked_seq >= 0)
                );
                CREATE TABLE watch_batch (
                    install_id TEXT NOT NULL,
                    seq INTEGER NOT NULL CHECK (seq >= 1),
                    committed_ms INTEGER NOT NULL,
                    PRIMARY KEY (install_id, seq)
                ) WITHOUT ROWID;
                """)
        }
        m.registerMigration("0007-filter-state") { db in
            try db.execute(sql: """
                CREATE TABLE filter_state (
                    stream TEXT PRIMARY KEY,
                    state BLOB NOT NULL
                );
                """)
        }
        m.registerMigration("0008-imports") { db in
            try db.execute(sql: """
                CREATE TABLE health_anchor (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    anchor BLOB NOT NULL
                );
                CREATE TABLE imported_route (
                    uuid TEXT PRIMARY KEY,
                    source TEXT NOT NULL,
                    imported_ms INTEGER NOT NULL
                );
                """)
        }
        m.registerMigration("0009-outbox-acks") { db in
            // When the hub acknowledged an operation; nil for a batch acknowledged locally (no upload).
            try db.execute(sql: "ALTER TABLE outbox_operation ADD COLUMN acked_ms INTEGER")
        }
        m.registerMigration("0010-watch-held") { db in
            // A watch batch that arrives above a gap, held unfiltered (its points as JSON) until the
            // batches below it are committed; the row goes in the transaction that commits it.
            try db.execute(sql: """
                CREATE TABLE watch_held (
                    install_id TEXT NOT NULL,
                    seq INTEGER NOT NULL CHECK (seq >= 2),
                    points BLOB NOT NULL,
                    received_ms INTEGER NOT NULL,
                    PRIMARY KEY (install_id, seq)
                ) WITHOUT ROWID;
                """)
        }
        m.registerMigration("0011-outbox-split") { db in
            // The batch a split piece came from; nil for an operation that is its own root. A root's
            // pieces are counted against its split budget.
            try db.execute(sql: """
                ALTER TABLE outbox_operation ADD COLUMN root_id INTEGER;
                CREATE INDEX outbox_operation_root ON outbox_operation(root_id);
                """)
        }
        m.registerMigration("0012-outbox-order") { db in
            // order_key: an operation's place in the FIFO, read as COALESCE(order_key, id) with id breaking
            // ties; a split piece or a requeued batch takes the place of the one it replaces.
            // split_count: splits made so far in a root's tree, kept on the root and never refunded.
            try db.execute(sql: """
                ALTER TABLE outbox_operation ADD COLUMN order_key INTEGER;
                ALTER TABLE outbox_operation ADD COLUMN split_count INTEGER NOT NULL DEFAULT 0;
                """)
        }
        m.registerMigration("0013-outbox-unverified") { db in
            // Refusal-class replies to one batch's background uploads that came without the task's pin
            // proof; the outbox treats the third as a refusal, so the count survives a relaunch.
            try db.execute(sql: "ALTER TABLE outbox_operation ADD COLUMN unverified_count INTEGER NOT NULL DEFAULT 0")
        }
        m.registerMigration("0014-outbox-held-by-delete") { db in
            // The area delete operation that holds this point back from Send again: sent after that
            // delete, it would draw a line through the deleted area that no break of its own can stop.
            try db.execute(sql: "ALTER TABLE pending_upload ADD COLUMN held_by INTEGER")
        }
        m.registerMigration("0015-import-undo") { db in
            // import_run: one GPX file or one Health run that stored points (IMP-12), found by the token its
            // sink carries; point.import_id names the run that stored a point (nil for tracking and for
            // imports from before this migration). undone_key: the keys an undo removed, permanent like a
            // tombstone, with the hub delete operation that carries them (DEC-058). import_run_key: every key a run
            // ever stored, kept when a day or area deletion removes the point, so an undo names them all (DEC-060);
            // outbox_operation.hub_kept: keys the hub left because another import wrote them. rules_revision: raised by
            // every zone, tombstone or undo write, so an import preview sees any edit since it was made.
            try db.execute(sql: """
                CREATE TABLE import_run (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    token TEXT NOT NULL UNIQUE,
                    source TEXT NOT NULL CHECK (source IN ('health', 'gpx', 'timeline')),
                    title TEXT NOT NULL,
                    created_ms INTEGER NOT NULL,
                    first_day TEXT NOT NULL,
                    last_day TEXT NOT NULL,
                    point_count INTEGER NOT NULL CHECK (point_count >= 0),
                    undone_ms INTEGER
                );
                ALTER TABLE point ADD COLUMN import_id INTEGER;
                CREATE INDEX point_import ON point(import_id) WHERE import_id IS NOT NULL;
                ALTER TABLE outbox_operation ADD COLUMN delete_import INTEGER;
                CREATE TABLE undone_key (
                    t_ms INTEGER NOT NULL,
                    source TEXT NOT NULL,
                    import_id INTEGER NOT NULL,
                    operation_id INTEGER NOT NULL,
                    PRIMARY KEY (t_ms, source)
                ) WITHOUT ROWID;
                CREATE INDEX undone_key_operation ON undone_key(operation_id);
                CREATE TABLE import_run_key (
                    import_id INTEGER NOT NULL,
                    t_ms INTEGER NOT NULL,
                    PRIMARY KEY (import_id, t_ms)
                ) WITHOUT ROWID;
                ALTER TABLE outbox_operation ADD COLUMN hub_kept INTEGER;
                CREATE TABLE rules_revision (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    value INTEGER NOT NULL
                );
                INSERT INTO rules_revision (id, value) VALUES (1, 0);
                CREATE TRIGGER rules_zone_insert AFTER INSERT ON zone
                BEGIN UPDATE rules_revision SET value = value + 1; END;
                CREATE TRIGGER rules_zone_update AFTER UPDATE ON zone
                BEGIN UPDATE rules_revision SET value = value + 1; END;
                CREATE TRIGGER rules_zone_delete AFTER DELETE ON zone
                BEGIN UPDATE rules_revision SET value = value + 1; END;
                CREATE TRIGGER rules_tombstone_insert AFTER INSERT ON tombstone
                BEGIN UPDATE rules_revision SET value = value + 1; END;
                CREATE TRIGGER rules_import_undone AFTER UPDATE OF undone_ms ON import_run
                BEGIN UPDATE rules_revision SET value = value + 1; END;
                """)
        }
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
            // `created_empty`: this store held no point, zone or outbox row when it got here. `PhoneStore` clears
            // it for a store that existed before this migration, so only a fresh install waits for its zones.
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
                    AND NOT EXISTS (SELECT 1 FROM outbox_operation);
                """)
        }
        m.registerMigration("0017-watch-committed") { db in
            // committed_seq: the highest n such that this phone itself committed every batch 1...n. A watch floor
            // (DEC-056) can lift acked_seq above it; watch_batch then keeps the records of batches committed between
            // the two, so a batch at or below the floor that this phone never committed is still committed. Before
            // the floor only commits moved acked_seq, so existing rows start equal.
            try db.execute(sql: """
                ALTER TABLE watch_ack ADD COLUMN committed_seq INTEGER NOT NULL DEFAULT 0 CHECK (committed_seq >= 0);
                UPDATE watch_ack SET committed_seq = acked_seq;
                """)
        }
        m.registerMigration("0018-point-watch-install") { db in
            // The watch install a watch point was received from, its upload device_id (DEC-059); null for other
            // sources and for watch points stored before, which go out under the phone install as they did.
            try db.execute(sql: "ALTER TABLE point ADD COLUMN watch_install TEXT")
        }
        m.registerMigration("0019-point-upload-withdrawn") { db in
            // Set when a zone write removes a fix's pending upload (round 3 blocker 1). It outlives the break flag and
            // any later repair: `markBreak` never queues such a fix again, and passes its break to the next fix.
            try db.execute(sql: "ALTER TABLE point ADD COLUMN upload_withdrawn INTEGER NOT NULL DEFAULT 0")
        }
        registerOutboxMigrations(&m)
        registerIdentityAndPurgeMigrations(&m)
        registerRecoveryDeleteMigration(&m)
        registerWatchPrivacyGapMigration(&m)
        registerManagedInputMigration(&m)
        return m
    }
}

extension Schema {
    private static func registerManagedInputMigration(_ m: inout DatabaseMigrator) {
        m.registerMigration("0026-managed-input") { db in
            try db.execute(sql: """
                CREATE TABLE point_input_position (
                    point_id INTEGER PRIMARY KEY REFERENCES point(id) ON DELETE CASCADE,
                    recovery_identity TEXT NOT NULL,
                    generation INTEGER NOT NULL CHECK (generation >= 0),
                    revision INTEGER NOT NULL CHECK (revision >= 0 AND revision >= generation)
                );
                CREATE INDEX point_input_cohort
                    ON point_input_position(recovery_identity, generation, revision, point_id);
                ALTER TABLE watch_held ADD COLUMN recovery_identity TEXT;
                ALTER TABLE watch_held ADD COLUMN recovery_generation INTEGER;
                ALTER TABLE watch_held ADD COLUMN recovery_revision INTEGER;
                ALTER TABLE watch_held ADD COLUMN recorded_after_ms INTEGER;
                CREATE TABLE managed_input_attempt (
                    batch_id INTEGER PRIMARY KEY REFERENCES outbox_operation(id) ON DELETE CASCADE,
                    operation_id TEXT NOT NULL UNIQUE,
                    recovery_identity TEXT NOT NULL,
                    generation INTEGER NOT NULL CHECK (generation >= 0),
                    revision INTEGER NOT NULL CHECK (revision >= 0 AND revision >= generation),
                    body_digest BLOB NOT NULL CHECK (length(body_digest) = 32),
                    watch_privacy_gaps BLOB NOT NULL,
                    received_count INTEGER NOT NULL CHECK (received_count > 0),
                    created_ms INTEGER NOT NULL
                );
                """)
        }
    }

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
