import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// The store a released version left on the phone, as SQL kept here and not made by today's migrator, so an edit to a
/// released migration cannot change it. At each release that ends at a new migration, add a file with its schema.
struct ReleasedSchema: Sendable, CustomTestStringConvertible {
    let version: String
    let migrations: [String]
    let sql: String

    static let all = [release100, release101, release102, release202710]

    var testDescription: String { version }

    /// Whether the release had a migration, for the rows of the tables it added.
    private func has(_ migration: String) -> Bool { migrations.contains(migration) }

    /// When the fixture's held batch arrived: 10 s before `noonDay1`, the test clock's default, so an upgrade opened
    /// then keeps it and one opened more than `GRDBPointSink.heldLimit` later releases it.
    static let heldReceivedMs: Int64 = 1_772_366_390_000

    /// Creates the store at `path` with synthetic rows in every table. Its zone lies far from its points.
    func makeStore(at path: String) throws {
        let queue = try DatabaseQueue(path: path)
        try queue.write { db in
            try db.execute(sql: sql)
            try db.execute(sql: "CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
            for id in migrations {
                try db.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES (?)", arguments: [id])
            }
            try db.execute(sql: Self.rows)
            if has("0023-area-delete-holds") {
                try db.execute(sql: "INSERT INTO area_delete_hold (point_id, operation_id, removed_gap) VALUES (1, 4, 1)")
            }
            if has("0024-recovery-deletes") {
                try db.execute(sql: """
                    INSERT INTO recovery_delete (operation_id, receipt_id, recovery_id, generation, revision)
                    VALUES (5, 'receipt', 'history', 2, 7)
                    """)
            }
            if has("0025-watch-privacy-gaps") {
                try db.execute(sql: "INSERT INTO watch_privacy_gap (watch_install, after_ms) VALUES (?, 1772366390000)",
                               arguments: [watchInstall.uuidString])
            }
            if has("0026-managed-input") {
                // The reserved upload is batch 2: its position belongs to that batch's Watch point, and it names the
                // privacy gap that lies before it.
                try db.execute(sql: """
                    INSERT INTO point_input_position (point_id, recovery_identity, generation, revision) VALUES (2, 'history', 2, 7)
                    """)
                let gaps = #"[{"device_id":"\#(watchInstall.uuidString)","after_ms":1772366390000}]"#
                try db.execute(sql: """
                    INSERT INTO managed_input_attempt (batch_id, operation_id, recovery_identity, generation, revision,
                        body_digest, watch_privacy_gaps, received_count, created_ms)
                    VALUES (2, 'input', 'history', 2, 7, zeroblob(32), ?, 1, 5)
                    """, arguments: [Data(gaps.utf8)])
            }
            if has("0027-delete-own-operations") {
                try db.execute(sql: "INSERT INTO recovery_delete_own (operation_id, input_id) VALUES (5, 'input')")
            }
            if has("0028-hub-store-mark") {
                try db.execute(sql: "INSERT INTO hub_store_mark (id, instance, deletions, seen_ms) VALUES (1, 'aa', 3, 9)")
            }
            try db.execute(
                sql: "INSERT INTO watch_held (install_id, seq, points, received_ms) VALUES (?, 9, ?, ?)",
                arguments: [
                    watchInstall.uuidString,
                    try HeldBatch(points: [makePoint(900, source: .watch)], breakAfter: false).encoded(),
                    Self.heldReceivedMs
                ])
            let last = makePoint(30)
            try FilterStateRows.save(ZoneFilterState(previousRaw: last, held: last), stream: "phone", db)
        }
        try queue.close()
    }

    /// Four points (phone, Watch, GPX, Health), one batch of each state, a day and an area delete and an undone import.
    private static let rows = """
        INSERT INTO rules_revision (id, value) VALUES (1, 0);
        INSERT INTO zone_restore (id, created_empty) VALUES (1, 0);
        INSERT INTO zone (id, name, lat, lon, radius_m, version, modified_ms)
        VALUES ('6F1C2B9A-3D4E-4F50-8A61-7B2C3D4E5F61', 'Z', -40, 100, 100, 3, 5);
        INSERT INTO zone_tombstone (id, version, modified_ms) VALUES ('6F1C2B9A-3D4E-4F50-8A61-7B2C3D4E5F62', 2, 4);
        INSERT INTO import_run (id, token, source, title, created_ms, first_day, last_day, point_count, undone_ms)
        VALUES (12, 'run-12', 'gpx', 'walk.gpx', 4, '2026-03-01', '2026-03-01', 1, NULL),
               (13, 'run-13', 'gpx', 'undone.gpx', 5, '2026-03-01', '2026-03-01', 2, 6);
        INSERT INTO import_run_key (import_id, t_ms) VALUES (12, 1772366402000), (13, 1772366500000), (13, 1772366501000);
        INSERT INTO point (id, t_ms, utc_offset_min, day, lat, lon, altitude, horizontal_accuracy, speed, course,
            source, event, synthetic, break_before, keep, import_id, watch_install, upload_withdrawn)
        VALUES (1, 1772366400000, 0, '2026-03-01', 10, -30, 5, 5, 1, 0, 'phone', NULL, 0, 1, 0, NULL, NULL, 0),
               (2, 1772366401000, 0, '2026-03-01', 10, -30, NULL, 5, 1, 0, 'watch', 'arrived', 0, 0, 1, NULL,
                   '\(watchInstall.uuidString)', 0),
               (3, 1772366402000, 0, '2026-03-01', 10, -30, NULL, -1, 1, 0, 'gpx', NULL, 1, 0, 0, 12, NULL, 0),
               (8, 1772366403000, 60, '2026-03-01', 10, -30, NULL, 5, 1, 0, 'health', NULL, 0, 0, 0, NULL, NULL, 1);
        INSERT INTO marker (point_id, event) VALUES (2, 'arrived');
        INSERT INTO outbox_operation (id, kind, state, created_ms, delete_day, delete_lat, delete_lon, delete_radius_m,
            local_deleted, hub_deleted, error_code, acked_ms, order_key, handed_off, landing_until_ms, delete_import)
        VALUES (1, 'batch', 'quarantined', 1, NULL, NULL, NULL, NULL, NULL, NULL, 'invalid_body', NULL, NULL, 0, 90, NULL),
               (2, 'batch', 'in_flight', 2, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, 1, 1, NULL, NULL),
               (3, 'delete', 'acknowledged', 3, '2026-02-01', NULL, NULL, NULL, 4, 4, NULL, 30, NULL, 0, NULL, NULL),
               (4, 'delete', 'queued', 4, NULL, 11, -31, 50, 0, NULL, NULL, NULL, NULL, 0, NULL, NULL),
               (5, 'delete', 'queued', 6, NULL, NULL, NULL, NULL, 1, NULL, NULL, NULL, NULL, 0, NULL, 13),
               (6, 'delete', 'queued', 6, NULL, NULL, NULL, NULL, 1, NULL, NULL, NULL, NULL, 0, NULL, 13);
        INSERT INTO undone_key (t_ms, source, import_id, operation_id)
        VALUES (1772366500000, 'gpx', 13, 5), (1772366501000, 'gpx', 13, 6);
        INSERT INTO pending_upload (point_id, batch_id, held_by) VALUES (1, 1, 4), (2, 2, NULL), (3, NULL, NULL);
        INSERT INTO tombstone (kind, day, lat, lon, radius_m, deleted_ms, operation_id)
        VALUES ('day', '2026-02-01', NULL, NULL, NULL, 3, 3), ('area', NULL, 11, -31, 50, 4, 4);
        INSERT INTO watch_ack (install_id, acked_seq, committed_seq) VALUES ('\(watchInstall.uuidString)', 7, 5);
        INSERT INTO watch_batch (install_id, seq, committed_ms) VALUES ('\(watchInstall.uuidString)', 7, 5);
        INSERT INTO health_anchor (id, anchor) VALUES (1, x'0102');
        INSERT INTO imported_route (uuid, source, imported_ms) VALUES ('route', 'health', 5);
        """
}

/// What a store holds, as text, so two states can be compared whole.
enum StoreContents {
    static func columns(_ db: Database) throws -> [String: [String]] {
        let tables = try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_schema WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name != 'grdb_migrations'
            """)
        return try Dictionary(uniqueKeysWithValues: tables.map { ($0, try db.columns(in: $0).map(\.name)) })
    }

    /// Every row of every table, or of the columns given.
    static func rows(_ db: Database, columns: [String: [String]]? = nil) throws -> [String: [String]] {
        var result: [String: [String]] = [:]
        for (table, names) in try columns ?? Self.columns(db) {
            let row = names.map { "quote(\"\($0)\")" }.joined(separator: " || ' | ' || ")
            result[table] = try String.fetchAll(db, sql: "SELECT \(row) FROM \"\(table)\" ORDER BY 1")
        }
        return result
    }

    /// The columns of every table and their rows in the store at `path`, which no one has open.
    static func read(at path: String) throws -> (columns: [String: [String]], rows: [String: [String]]) {
        try DatabaseQueue(path: path).read { db in (try columns(db), try rows(db)) }
    }

    /// The SQL of every table, index and trigger by name, without the layout and the quotes SQLite may add.
    static func schema(_ db: Database) throws -> [String: String] {
        let rows = try Row.fetchAll(db, sql: "SELECT name, sql FROM sqlite_schema WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%'")
        return Dictionary(uniqueKeysWithValues: rows.map { row -> (String, String) in
            let sql: String = row["sql"]
            let words = sql.replacingOccurrences(of: "\"", with: "").split(whereSeparator: \.isWhitespace)
            return (row["name"], words.joined(separator: " "))
        })
    }
}
