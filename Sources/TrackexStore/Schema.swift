import GRDB

/// The phone store's numbered migrations. A migration is never edited once released; a schema
/// change is a new numbered migration appended at the end.
enum Schema {
    static let migrationIdentifiers = [
        "0001-points", "0002-markers", "0003-zones", "0004-outbox", "0005-tombstones",
        "0006-watch-ack", "0007-filter-state", "0008-imports", "0009-outbox-acks",
        "0010-watch-held", "0011-outbox-split", "0012-outbox-order", "0013-outbox-unverified",
        "0014-outbox-held-by-delete", "0015-watch-committed", "0016-point-watch-install"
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
        m.registerMigration("0015-watch-committed") { db in
            // committed_seq: the highest n such that this phone itself committed every batch 1...n. A watch floor
            // (DEC-056) can lift acked_seq above it; watch_batch then keeps the records of batches committed between
            // the two, so a batch at or below the floor that this phone never committed is still committed. Before
            // the floor only commits moved acked_seq, so existing rows start equal.
            try db.execute(sql: """
                ALTER TABLE watch_ack ADD COLUMN committed_seq INTEGER NOT NULL DEFAULT 0 CHECK (committed_seq >= 0);
                UPDATE watch_ack SET committed_seq = acked_seq;
                """)
        }
        m.registerMigration("0016-point-watch-install") { db in
            // The watch install a watch point was received from, its upload device_id (DEC-059); null for other
            // sources and for watch points stored before, which go out under the phone install as they did.
            try db.execute(sql: "ALTER TABLE point ADD COLUMN watch_install TEXT")
        }
        return m
    }
}
