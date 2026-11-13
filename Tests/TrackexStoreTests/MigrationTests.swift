import Foundation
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
}
