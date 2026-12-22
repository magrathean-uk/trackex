import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

@Suite struct MigrationTests {
    static let tables: Set<String> = [
        "point", "marker", "zone", "outbox_operation", "pending_upload", "tombstone", "watch_ack", "watch_batch",
        "filter_state", "health_anchor", "imported_route", "watch_held"
    ]

    @Test func fromEmptyAppliesEveryNumberedMigrationInOrder() throws {
        let db = try TempDatabase()
        let store = try db.open()
        #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
        #expect(Schema.migrationIdentifiers == Schema.migrationIdentifiers.sorted())
        #expect(try store.tableNames().isSuperset(of: Self.tables))
        for table in Self.tables { #expect(try store.rowCount(table) == 0) }
    }

    @Test func secondRunAppliesNothingAndKeepsData() async throws {
        let db = try TempDatabase()
        do {
            let store = try db.open()
            let receipt = try await store.pointSink.commit(track(from: 0, count: 3), origin: .phone, endOfStream: true)
            #expect(receipt.stored == 3)
            try await store.zoneStore.save(Zone(
                id: UUID(), name: "Z", circle: ZoneCircle(centre: Coordinate(latitude: 0, longitude: 0), radiusMetres: 100)))
        }
        let reopened = try db.open()
        #expect(try reopened.appliedMigrations() == Schema.migrationIdentifiers)
        #expect(try await reopened.pendingPoints().count == 3)
        #expect(try await reopened.zoneStore.zones().count == 1)
        let third = try db.open()
        #expect(try third.appliedMigrations() == Schema.migrationIdentifiers)
        #expect(try third.rowCount("point") == 3)
    }

    @Test func inMemoryStoreMigrates() throws {
        let store = try PhoneStore.inMemory()
        #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
    }

    /// The full order: import undo, zone records, then the watch floor migrations.
    @Test func phoneMigrationsRunInTheirNumberedOrder() {
        #expect(Array(Schema.migrationIdentifiers.suffix(14)) == [
            "0015-import-undo", "0016-zone-records", "0017-watch-committed", "0018-point-watch-install",
            "0019-point-upload-withdrawn", "0020-outbox-handed-off", "0021-outbox-landing-window",
            "0022-watch-point-identity", "0023-area-delete-holds", "0024-recovery-deletes", "0025-watch-privacy-gaps", "0026-managed-input",
            "0027-delete-own-operations",
            "0028-hub-store-mark"
        ])
        #expect(Schema.zoneRecordsMigration == "0016-zone-records")
    }

    /// A store as build 10 left it (through 0010-watch-held) with a point, a zone and a watch ack: every later
    /// migration runs in order, nothing is lost, and the store is never taken for a fresh install.
    @Test func upgradeFromBuildTenKeepsEverythingAndIsNotAFreshInstall() async throws {
        let db = try TempDatabase()
        do {
            let queue = try DatabaseQueue(path: db.path)
            try Schema.migrator.migrate(queue, upTo: "0010-watch-held")
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO zone (id, name, lat, lon, radius_m) VALUES (?, 'Z', 0, 0, 100)",
                               arguments: [UUID().uuidString])
                try db.execute(sql: "INSERT INTO watch_ack (install_id, acked_seq) VALUES ('w', 4)")
                // Old points go in before the upgrade, so losing one fails the count below.
                for timeMs in [1, 2] {
                    try db.execute(sql: """
                        INSERT INTO point (t_ms, utc_offset_min, day, lat, lon, horizontal_accuracy, speed, course,
                            source, synthetic, break_before, keep)
                        VALUES (?, 0, '2026-01-01', 10, -30, 5, 1, 0, 'phone', 0, 0, 0)
                        """, arguments: [timeMs])
                }
            }
        }
        do {
            let store = try db.open()
            _ = try await store.pointSink.commit(track(from: 100, count: 2), origin: .phone, endOfStream: true)
        }
        let store = try db.open()
        #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
        #expect(try !store.isFreshInstall())
        #expect(try store.zoneStore.snapshot().records.map(\.version) == [1])
        #expect(try store.rowCount("point") == 4)
        let queue = try DatabaseQueue(path: db.path)
        let committed = try await queue.read { db in
            try Int.fetchOne(db, sql: "SELECT committed_seq FROM watch_ack WHERE install_id = 'w'")
        }
        #expect(committed == 4)
        let columns = try await queue.read { db in try db.columns(in: "point").map(\.name) }
        #expect(columns.contains("watch_install"))
    }

    /// An empty build 10 store is still an upgrade: it does not wait for its zones.
    @Test func anEmptyBuildTenStoreIsNotAFreshInstall() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "0010-watch-held")
        let store = try PhoneStore(writer: queue, clock: { Date() }, zoneFilter: ZoneFilter(), fault: nil)
        #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
        #expect(try !store.isFreshInstall())
    }

    /// A test build of integrate/post-r1 applied 0017 and 0018 without 0016: the zone records migration still
    /// runs and the store counts as upgraded.
    @Test func aStoreWithTheWatchFloorButNoZoneRecordsGetsThem() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "0015-import-undo")
        try queue.write { db in
            try db.execute(sql: """
                ALTER TABLE watch_ack ADD COLUMN committed_seq INTEGER NOT NULL DEFAULT 0 CHECK (committed_seq >= 0);
                ALTER TABLE point ADD COLUMN watch_install TEXT;
                INSERT INTO grdb_migrations (identifier) VALUES ('0017-watch-committed'), ('0018-point-watch-install');
                """)
            try db.execute(sql: "INSERT INTO zone (id, name, lat, lon, radius_m) VALUES (?, 'Z', 0, 0, 100)",
                           arguments: [UUID().uuidString])
        }
        let store = try PhoneStore(writer: queue, clock: { Date() }, zoneFilter: ZoneFilter(), fault: nil)
        #expect(Set(try store.appliedMigrations()) == Set(Schema.migrationIdentifiers))
        #expect(try !store.isFreshInstall())
        #expect(try store.zoneStore.snapshot().records.map(\.version) == [1])
    }

    /// The watch floor migrations come after the import undo and zone records ones.
    @Test func watchFloorMigrationsFollowImportUndo() {
        let ids = Schema.migrationIdentifiers
        let undo = ids.firstIndex(of: "0015-import-undo")
        let committed = ids.firstIndex(of: "0017-watch-committed")
        let watchInstall = ids.firstIndex(of: "0018-point-watch-install")
        #expect(undo != nil && committed != nil && watchInstall != nil)
        if let undo, let committed, let watchInstall { #expect(undo < committed && committed < watchInstall) }
    }

    /// A store at 0015-import-undo gains committed_seq equal to its acked_seq and a null watch install.
    @Test func upgradeFromImportUndoKeepsTheAckAsCommitted() throws {
        let db = try TempDatabase()
        do {
            let queue = try DatabaseQueue(path: db.path)
            try Schema.migrator.migrate(queue, upTo: "0015-import-undo")
            try queue.write { db in
                try db.execute(sql: "INSERT INTO watch_ack (install_id, acked_seq) VALUES ('w', 7)")
            }
        }
        let store = try db.open()
        #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
        let queue = try DatabaseQueue(path: db.path)
        let committed = try queue.read { db in
            try Int.fetchOne(db, sql: "SELECT committed_seq FROM watch_ack WHERE install_id = 'w'")
        }
        #expect(committed == 7)
        let columns = try queue.read { db in try db.columns(in: "point").map(\.name) }
        #expect(columns.contains("watch_install"))
    }
    @Test func upgradePreservesReferencesAndSeparatesWatchInstalls() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "0021-outbox-landing-window")
        let watch = makePoint(0, source: .watch)
        let ms = Int64((watch.timestamp.timeIntervalSince1970 * 1_000).rounded())
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO import_run (id, token, source, title, created_ms, first_day, last_day, point_count)
                VALUES (12, 'health-fixture', 'health', 'Fixture', 4, '2026-03-01', '2026-03-01', 1);
                INSERT INTO point (id, t_ms, utc_offset_min, day, lat, lon, horizontal_accuracy, speed, course,
                    source, event, synthetic, break_before, keep, import_id, watch_install, upload_withdrawn)
                VALUES (7, ?, 0, '2026-03-01', 10, -30, 5, 0, 0, 'watch', 'arrived', 0, 1, 1, NULL, NULL, 0),
                       (8, ?, 0, '2026-03-01', 10, -30, 5, 1, 0, 'health', NULL, 0, 0, 0, 12, NULL, 1),
                       (90, ?, 0, '2026-03-01', 10, -30, 5, 1, 0, 'phone', NULL, 0, 0, 0, NULL, NULL, 0);
                DELETE FROM point WHERE id = 90;
                INSERT INTO marker (point_id, event) VALUES (7, 'arrived');
                INSERT INTO outbox_operation (id, kind, created_ms, state, acked_ms) VALUES (3, 'batch', 4, 'queued', 5);
                INSERT INTO pending_upload (point_id, batch_id) VALUES (7, 3);
                INSERT INTO watch_ack (install_id, acked_seq, committed_seq) VALUES ('a', 8, 6);
                """, arguments: [ms, ms, ms])
        }
        _ = try PhoneStore(writer: queue, clock: { Date() }, zoneFilter: ZoneFilter(), fault: nil)
        try queue.write { db in
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM pragma_foreign_key_check") == 0)
            #expect(try Int.fetchOne(
                db, sql: "SELECT count(*) FROM point WHERE id = 7 AND watch_install IS NULL AND break_before = 1 AND keep = 1"
            ) == 1)
            #expect(try Int.fetchOne(
                db, sql: "SELECT count(*) FROM point WHERE id = 8 AND import_id = 12 AND upload_withdrawn = 1"
            ) == 1)
            #expect(try Int.fetchOne(db, sql: """
                SELECT count(*) FROM marker JOIN pending_upload USING (point_id) WHERE point_id = 7 AND batch_id = 3
                """) == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT committed_seq FROM watch_ack WHERE install_id = 'a'") == 6)
            let a = try PointRows.insert(watch, watchInstall: "a", db)
            let b = try PointRows.insert(watch, watchInstall: "b", db)
            #expect(a != nil && b != nil && a != b)
            #expect(try PointRows.insert(watch, watchInstall: "a", db) == nil)
            #expect(try PointRows.insert(watch, db) == nil)
            let phone = makePoint(0, source: .phone)
            #expect(try PointRows.insert(phone, watchInstall: "a", db) != nil)
            #expect(try PointRows.insert(phone, watchInstall: "b", db) == nil)
            #expect((a ?? 0) > 90)
        }
        _ = try PhoneStore(writer: queue, clock: { Date() }, zoneFilter: ZoneFilter(), fault: nil)
        #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM point") } == 5)
    }

    @Test func failedPointMigrationRollsBack() throws {
        let temporary = try TempDatabase()
        let queue = try DatabaseQueue(path: temporary.path)
        try Schema.migrator.migrate(queue, upTo: "0021-outbox-landing-window")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO point (t_ms, utc_offset_min, day, lat, lon, horizontal_accuracy, speed, course,
                    source, synthetic, break_before, keep)
                VALUES (1, 0, '2026-01-01', 10, -30, 5, 1, 0, 'phone', 0, 0, 0)
                """)
            try db.execute(sql: "CREATE INDEX point_identity_watch ON zone(id)")
        }
        let schemaBefore = try queue.read { db in
            try String.fetchAll(db, sql: "SELECT sql FROM sqlite_schema WHERE sql IS NOT NULL ORDER BY type, name")
        }
        #expect(throws: (any Error).self) {
            try PhoneStore(writer: queue, clock: { Date() }, zoneFilter: ZoneFilter(), fault: nil)
        }
        try queue.read { db in
            let schemaAfter = try String.fetchAll(db, sql: "SELECT sql FROM sqlite_schema WHERE sql IS NOT NULL ORDER BY type, name")
            #expect(schemaAfter == schemaBefore)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM point WHERE t_ms = 1 AND lat = 10 AND lon = -30") == 1)
            let columns = try db.columns(in: "point")
            let completed = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM grdb_migrations WHERE identifier = '0022-watch-point-identity'")
            let violations = try Int.fetchOne(db, sql: "SELECT count(*) FROM pragma_foreign_key_check")
            #expect(columns.contains { $0.name == "watch_install" })
            #expect(completed == 0)
            #expect(violations == 0)
        }
        try queue.write { try $0.execute(sql: "DROP INDEX point_identity_watch") }
        let reopened = try temporary.open()
        #expect(try reopened.appliedMigrations() == Schema.migrationIdentifiers)
        #expect(try reopened.rowCount("point") == 1)
    }

    /// Opt in with TRACKEX_MIGRATION_BENCH=1; all positions are generated synthetic values.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRACKEX_MIGRATION_BENCH"] == "1"))
    func largeStoreMigrationTiming() throws {
        for count in [1_000_000, 5_000_000] {
            let temporary = try TempDatabase()
            do {
                let queue = try DatabaseQueue(path: temporary.path)
                try Schema.migrator.migrate(queue, upTo: "0021-outbox-landing-window")
                try queue.write { db in
                    try db.execute(sql: """
                        WITH RECURSIVE numbers(n) AS (
                            VALUES (1) UNION ALL SELECT n + 1 FROM numbers WHERE n < ?
                        )
                        INSERT INTO point (t_ms, utc_offset_min, day, lat, lon, horizontal_accuracy,
                            speed, course, source, synthetic, break_before, keep)
                        SELECT n, 0, '2026-01-01', 10.0, -30.0, 5.0, 1.0, 0.0, 'phone', 0, 0, 0
                        FROM numbers
                        """, arguments: [count])
                }
            }
            let start = ContinuousClock.now
            let store = try temporary.open()
            let elapsed = start.duration(to: .now)
            #expect(try store.rowCount("point") == count)
            print("MIGRATION_BENCH points=\(count) elapsed=\(elapsed)")
        }
    }
}
