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

    /// The watch floor migrations come after the import undo one (0016 is left for another branch's zone meta).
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
