import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// A migration cut off inside its transaction (the launch killed mid-upgrade) and the launch's pending-upgrade check.
@Suite struct MigrationInterruptTests {
    struct Interrupted: Error {}

    static let lastBuildMigration = "0021-outbox-landing-window"

    /// A store as a build that stopped at `lastBuildMigration` left it, with one synthetic point.
    static func olderStore(at path: String) throws {
        let queue = try DatabaseQueue(path: path)
        try Schema.migrator.migrate(queue, upTo: lastBuildMigration)
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO point (t_ms, utc_offset_min, day, lat, lon, horizontal_accuracy, speed, course,
                    source, synthetic, break_before, keep)
                VALUES (1, 0, '2026-01-01', 10, -30, 5, 1, 0, 'phone', 0, 0, 0)
                """)
        }
    }

    static func schema(at path: String) throws -> (sql: [String], applied: [String]) {
        let queue = try DatabaseQueue(path: path)
        return try queue.read { db in
            (try String.fetchAll(db, sql: "SELECT sql FROM sqlite_schema WHERE sql IS NOT NULL ORDER BY type, name"),
             try Schema.migrator.appliedMigrations(db))
        }
    }

    @Test func aMigrationInterruptedInsideItsTransactionLeavesTheOldSchemaAndCompletesOnTheNextOpen() throws {
        let temporary = try TempDatabase()
        try Self.olderStore(at: temporary.path)
        let before = try Self.schema(at: temporary.path)
        #expect(before.applied.count < Schema.migrationIdentifiers.count, "the older store has migrations pending")

        let reached = Mutex<[Int]>([])
        #expect(throws: Interrupted.self) {
            try PhoneStore(path: temporary.path, migrationCommit: { index in
                reached.withLock { $0.append(index) }
                throw Interrupted()
            })
        }
        #expect(reached.withLock { $0 } == [0], "the first pending migration was cut off just before its commit")
        let after = try Self.schema(at: temporary.path)
        #expect(after.sql == before.sql)
        #expect(after.applied == before.applied)

        let reopened = try temporary.open()
        #expect(try reopened.appliedMigrations() == Schema.migrationIdentifiers)
        #expect(try reopened.rowCount("point") == 1)
    }

    @Test func onlyAnExistingStoreWithMigrationsPendingNeedsMigration() throws {
        let temporary = try TempDatabase()
        #expect(try PhoneStore.needsMigration(path: temporary.path) == false, "a fresh install")
        #expect(!FileManager.default.fileExists(atPath: temporary.path), "the check creates nothing")
        try Self.olderStore(at: temporary.path)
        #expect(try PhoneStore.needsMigration(path: temporary.path))
        _ = try temporary.open()
        #expect(try PhoneStore.needsMigration(path: temporary.path) == false)
    }
}
