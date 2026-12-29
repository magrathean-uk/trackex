import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// Every released store, with rows in every table, opened by this build.
@Suite struct ReleasedUpgradeTests {
    struct Interrupted: Error {}

    @Test(arguments: ReleasedSchema.all)
    func theMigrationsOfAReleaseStillMakeItsSchema(release: ReleasedSchema) throws {
        #expect(Array(Schema.migrationIdentifiers.prefix(release.migrations.count)) == release.migrations)
        let old = try TempDatabase()
        try release.makeStore(at: old.path)
        let released = try DatabaseQueue(path: old.path).read { try StoreContents.schema($0) }
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: try #require(release.migrations.last))
        let now = try queue.read { try StoreContents.schema($0) }
        #expect(now == released, "a released migration was edited")
    }

    @Test(arguments: ReleasedSchema.all)
    func anUpgradeKeepsEveryRowAndEndsAtTheSchemaOfANewStore(release: ReleasedSchema) async throws {
        let database = try TempDatabase()
        try release.makeStore(at: database.path)
        let (columns, before) = try StoreContents.read(at: database.path)
        #expect(before.filter { $0.value.isEmpty }.keys.sorted() == [], "every table holds a row")

        let store = try database.open()
        #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
        try verify(store, holds: before, columns: columns)
        let fresh = try PhoneStore.inMemory()
        let expected = try await fresh.writer.read { try StoreContents.schema($0) }
        #expect(try await store.writer.read { try StoreContents.schema($0) } == expected)

        // What the rows mean is kept as well: nothing is known of how the old imports ended, and each queued undo
        // still names its own key.
        let runs = try await store.importRuns()
        #expect(runs.map(\.completion) == [.unknown, .unknown])
        #expect(runs.map(\.hubUndo) == [.pending, nil])
        #expect(try await store.undoKeys(operation: 5)?.timestamps == [Date(storeMilliseconds: 1_772_366_500_000)])
        #expect(try await store.undoKeys(operation: 6)?.timestamps == [Date(storeMilliseconds: 1_772_366_501_000)])
    }

    /// Cut off before the commit of each pending migration in turn, the store keeps its rows and the next start
    /// finishes the upgrade.
    @Test(arguments: ReleasedSchema.all)
    func anUpgradeCutOffAtAnyMigrationLosesNothing(release: ReleasedSchema) throws {
        for cutoff in 0..<(Schema.migrationIdentifiers.count - release.migrations.count) {
            let database = try TempDatabase()
            try release.makeStore(at: database.path)
            let (columns, before) = try StoreContents.read(at: database.path)
            let reached = Mutex<Int?>(nil)
            #expect(throws: Interrupted.self) {
                try PhoneStore(path: database.path, migrationCommit: { index in
                    reached.withLock { $0 = index }
                    if index == cutoff { throw Interrupted() }
                })
            }
            #expect(reached.withLock { $0 } == cutoff)
            let applied = try DatabaseQueue(path: database.path).read { try Schema.migrator.appliedMigrations($0) }
            #expect(applied == Array(Schema.migrationIdentifiers.prefix(release.migrations.count + cutoff)))

            let store = try database.open()
            #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
            try verify(store, holds: before, columns: columns)
        }
    }

    /// An upgraded store marks no old delete as meant to have no cutoff, and keeps a removed clock-ahead fix out.
    @Test(arguments: ReleasedSchema.all)
    func anUpgradedStoreKeepsNewEvidence(release: ReleasedSchema) async throws {
        let database = try TempDatabase()
        try release.makeStore(at: database.path)
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 30 * 86_400))
        let store = try database.open(clock: clock)
        let (marked, keys) = try await store.writer.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM outbox_operation WHERE no_cutoff != 0"),
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM deleted_fix"))
        }
        #expect(marked == 0)
        #expect(keys == 0)

        let fix = makePoint(30 * 86_400 + 90, metresNorth: 500_000, source: .watch)
        let before = try #require(UUID(uuidString: "2C3D4E5F-6A7B-4C8D-9E0F-1A2B3C4D5E6F"))
        let first = try await store.pointSink.commit([fix], origin: watchOrigin(1, install: before), endOfStream: true)
        #expect(first.stored == 1)
        #expect(try await store.deleteLocally(.day(fix.day)).localDeleted == 1)
        let install = try #require(UUID(uuidString: "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D"))
        let replay = try await store.pointSink.commit([fix], origin: watchOrigin(1, install: install), endOfStream: true)
        #expect(replay.stored == 0)
    }

    private func verify(_ store: PhoneStore, holds before: [String: [String]], columns: [String: [String]]) throws {
        try store.writer.read { db in
            let after = try StoreContents.rows(db, columns: columns)
            for table in before.keys.sorted() { #expect(after[table] == before[table], "\(table)") }
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pragma_foreign_key_check") == 0)
        }
    }
}

/// A first install and an upgrade from a store older than the zone records, cut off part way.
@Suite struct InterruptedInstallTests {
    /// The migrations before the one that decides whether the store waits for its zones.
    static let early = Array(Schema.migrationIdentifiers.prefix { $0 != Schema.zoneRecordsMigration })

    private func waitsForZones(_ queue: DatabaseQueue) throws -> Bool {
        try Schema.migrator(opening: queue).migrate(queue)
        return try queue.read { try Bool.fetchOne($0, sql: "SELECT created_empty FROM zone_restore") } == true
    }

    @Test(arguments: InterruptedInstallTests.early) func aFirstInstallCutOffEarlyStillWaitsForItsZones(last: String) throws {
        let queue = try DatabaseQueue()
        try Schema.migrator(opening: queue).migrate(queue, upTo: last)
        #expect(try waitsForZones(queue))
    }

    @Test func aFirstInstallCutOffBeforeItsFirstMigrationStillWaitsForItsZones() throws {
        let queue = try DatabaseQueue()
        _ = try Schema.migrator(opening: queue)
        #expect(try waitsForZones(queue))
    }

    @Test func anEmptyStoreOfAnEarlierBuildDoesNotWait() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "0010-watch-held")
        #expect(try !waitsForZones(queue))
    }
}
