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
        #expect(Array(Schema.migrationIdentifiers.suffix(8)) == [
            "0015-import-undo", "0016-zone-records", "0017-watch-committed", "0018-point-watch-install",
            "0019-point-upload-withdrawn", "0020-outbox-handed-off", "0021-outbox-landing-window", "0022-outbox-hub"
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
            }
        }
        do {
            let store = try db.open()
            _ = try await store.pointSink.commit(track(from: 0, count: 2), origin: .phone, endOfStream: true)
        }
        let store = try db.open()
        #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
        #expect(try !store.isFreshInstall())
        #expect(try store.zoneStore.snapshot().records.map(\.version) == [1])
        #expect(try store.rowCount("point") == 2)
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
}
