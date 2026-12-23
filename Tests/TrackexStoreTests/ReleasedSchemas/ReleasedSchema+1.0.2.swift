// The phone store of 1.0.2, from the sources of tag app-v1.0.2. A released schema: never edited.
// It ends at the same migration as 2026.12.0, whose tag is not public.
extension ReleasedSchema {
    static let release102 = ReleasedSchema(
        version: "1.0.2",
        migrations: [
            "0001-points", "0002-markers", "0003-zones", "0004-outbox", "0005-tombstones", "0006-watch-ack",
            "0007-filter-state", "0008-imports", "0009-outbox-acks", "0010-watch-held", "0011-outbox-split",
            "0012-outbox-order", "0013-outbox-unverified", "0014-outbox-held-by-delete", "0015-import-undo",
            "0016-zone-records", "0017-watch-committed", "0018-point-watch-install", "0019-point-upload-withdrawn",
            "0020-outbox-handed-off", "0021-outbox-landing-window", "0022-watch-point-identity",
            "0023-area-delete-holds", "0024-recovery-deletes", "0025-watch-privacy-gaps", "0026-managed-input",
            "0027-delete-own-operations"
        ],
        sql: """
            CREATE TABLE marker (
                point_id INTEGER PRIMARY KEY REFERENCES point(id) ON DELETE CASCADE,
                event TEXT NOT NULL CHECK (event IN ('arrived', 'left'))
            );
            CREATE TABLE zone (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                lat REAL NOT NULL,
                lon REAL NOT NULL,
                radius_m REAL NOT NULL CHECK (radius_m BETWEEN 10 AND 5000)
            , version INTEGER NOT NULL DEFAULT 1, modified_ms INTEGER NOT NULL DEFAULT 0);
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
            , acked_ms INTEGER, root_id INTEGER, order_key INTEGER, split_count INTEGER NOT NULL DEFAULT 0,
                unverified_count INTEGER NOT NULL DEFAULT 0, delete_import INTEGER, hub_kept INTEGER,
                handed_off INTEGER NOT NULL DEFAULT 0, landing_until_ms INTEGER);
            CREATE TABLE pending_upload (
                point_id INTEGER PRIMARY KEY REFERENCES point(id) ON DELETE CASCADE,
                batch_id INTEGER REFERENCES outbox_operation(id) ON DELETE RESTRICT
            , held_by INTEGER);
            CREATE INDEX pending_upload_batch ON pending_upload(batch_id);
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
            CREATE TABLE watch_ack (
                install_id TEXT PRIMARY KEY,
                acked_seq INTEGER NOT NULL CHECK (acked_seq >= 0)
            , committed_seq INTEGER NOT NULL DEFAULT 0 CHECK (committed_seq >= 0));
            CREATE TABLE watch_batch (
                install_id TEXT NOT NULL,
                seq INTEGER NOT NULL CHECK (seq >= 1),
                committed_ms INTEGER NOT NULL,
                PRIMARY KEY (install_id, seq)
            ) WITHOUT ROWID;
            CREATE TABLE filter_state (
                stream TEXT PRIMARY KEY,
                state BLOB NOT NULL
            );
            CREATE TABLE health_anchor (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                anchor BLOB NOT NULL
            );
            CREATE TABLE imported_route (
                uuid TEXT PRIMARY KEY,
                source TEXT NOT NULL,
                imported_ms INTEGER NOT NULL
            );
            CREATE TABLE watch_held (
                install_id TEXT NOT NULL,
                seq INTEGER NOT NULL CHECK (seq >= 2),
                points BLOB NOT NULL,
                received_ms INTEGER NOT NULL, recovery_identity TEXT, recovery_generation INTEGER,
                recovery_revision INTEGER, recorded_after_ms INTEGER,
                PRIMARY KEY (install_id, seq)
            ) WITHOUT ROWID;
            CREATE INDEX outbox_operation_root ON outbox_operation(root_id);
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
            CREATE TABLE rules_revision (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                value INTEGER NOT NULL
            );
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
            CREATE TABLE zone_tombstone (
                id TEXT PRIMARY KEY,
                version INTEGER NOT NULL,
                modified_ms INTEGER NOT NULL
            );
            CREATE TABLE zone_restore (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                created_empty INTEGER NOT NULL
            );
            CREATE TABLE "point" (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                t_ms INTEGER NOT NULL, utc_offset_min INTEGER NOT NULL, day TEXT NOT NULL,
                lat REAL NOT NULL, lon REAL NOT NULL, altitude REAL,
                horizontal_accuracy REAL NOT NULL, speed REAL NOT NULL, course REAL NOT NULL,
                source TEXT NOT NULL, event TEXT, synthetic INTEGER NOT NULL,
                break_before INTEGER NOT NULL, keep INTEGER NOT NULL, import_id INTEGER,
                watch_install TEXT, upload_withdrawn INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX point_day ON point(day);
            CREATE INDEX point_lat_lon ON point(lat, lon);
            CREATE INDEX point_import ON point(import_id) WHERE import_id IS NOT NULL;
            CREATE INDEX point_time_source ON point(t_ms, source);
            CREATE UNIQUE INDEX point_identity_unknown ON point(t_ms, source)
                WHERE source != 'watch' OR watch_install IS NULL;
            CREATE UNIQUE INDEX point_identity_watch ON point(t_ms, source, watch_install)
                WHERE source = 'watch' AND watch_install IS NOT NULL;
            CREATE TABLE area_delete_hold (
                point_id INTEGER NOT NULL REFERENCES pending_upload(point_id) ON DELETE CASCADE,
                operation_id INTEGER NOT NULL, removed_gap INTEGER NOT NULL CHECK (removed_gap IN (0, 1)),
                PRIMARY KEY (point_id, operation_id)
            ) WITHOUT ROWID;
            CREATE INDEX area_delete_hold_operation ON area_delete_hold(operation_id);
            CREATE TABLE recovery_delete (
                operation_id INTEGER PRIMARY KEY REFERENCES outbox_operation(id) ON DELETE CASCADE,
                receipt_id TEXT NOT NULL UNIQUE, recovery_id TEXT NOT NULL,
                generation INTEGER NOT NULL, revision INTEGER NOT NULL
            , own_sealed INTEGER NOT NULL DEFAULT 1);
            CREATE TABLE watch_privacy_gap (
                watch_install TEXT NOT NULL, after_ms INTEGER NOT NULL,
                pending INTEGER NOT NULL DEFAULT 1 CHECK (pending IN (0, 1)),
                PRIMARY KEY (watch_install, after_ms)
            ) WITHOUT ROWID;
            CREATE TABLE point_input_position (
                point_id INTEGER PRIMARY KEY REFERENCES point(id) ON DELETE CASCADE,
                recovery_identity TEXT NOT NULL,
                generation INTEGER NOT NULL CHECK (generation >= 0),
                revision INTEGER NOT NULL CHECK (revision >= 0 AND revision >= generation)
            );
            CREATE INDEX point_input_cohort
                ON point_input_position(recovery_identity, generation, revision, point_id);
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
            CREATE TABLE recovery_delete_own (
                operation_id INTEGER NOT NULL REFERENCES recovery_delete(operation_id) ON DELETE CASCADE,
                input_id TEXT NOT NULL, PRIMARY KEY (operation_id, input_id)
            ) WITHOUT ROWID;
            """)
}
