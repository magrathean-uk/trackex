import Foundation
import GRDB
import SQLite3
import Testing
import TrackexCore
@testable import TrackexStore

/// #86: migration 0032 changes what the landing statements read, never what they answer. All rows are synthetic.
@Suite struct LandingIndexTests {
    /// A repeatable generator (SplitMix64), so a failing workload can be run again from its seed.
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
            z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
            return z ^ (z >> 31)
        }
    }

    private static let rows: Int64 = 30
    private static let baseMs = Int64(noonDay1) * 1000
    private static let weekMs: Int64 = 7 * 86_400_000
    /// Legacy, cancellation pending, ended, ending now, running, a whole window, too long and no window at all.
    private static let windows: [Int64?] = [
        nil, nil, -1, -2, baseMs - 3_600_000, baseMs - 1, baseMs, baseMs + 1, baseMs + 60_000,
        baseMs + 120_000, baseMs + 120_001, baseMs + weekMs
    ]

    /// Any kind and state, with shared and reordered FIFO places as splits and "Send again" leave them.
    private func fill(_ queue: DatabaseQueue, seed: UInt64) throws {
        var random = Seeded(state: seed)
        // A sparse workload often has no window ahead of a delete.
        let windows = seed.isMultiple(of: 3) ? Self.windows + Array(repeating: nil, count: 80) : Self.windows
        try queue.write { db in
            for id in 1...Self.rows {
                let delete = Int.random(in: 0..<4, using: &random) == 0
                let states = ["queued", "in_flight", "acknowledged", "quarantined"]
                let place: Int64? = Bool.random(using: &random) ? Int64.random(in: 1...Self.rows, using: &random) : nil
                try db.execute(
                    sql: """
                        INSERT INTO outbox_operation (id, kind, state, created_ms, order_key, landing_until_ms)
                        VALUES (?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [
                        id, delete ? "delete" : "batch", states.randomElement(using: &random), id, place,
                        windows.randomElement(using: &random) ?? nil
                    ])
            }
        }
    }

    private func contents(_ writer: DatabaseQueue) throws -> [String] {
        try writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, kind, state, order_key, landing_until_ms, hub_deleted, acked_ms
                FROM outbox_operation ORDER BY id
                """).map(\.description)
        }
    }

    /// The same history before and after the upgrade, asked for every id (batches and a missing one included) while
    /// the clock runs on, reaches the end of a window, goes back a week and jumps ahead.
    @Test(arguments: 0..<24 as Range<UInt64>)
    func resultsMatchTheReleasedStatements(seed: UInt64) async throws {
        let released = try DatabaseQueue()
        let upgraded = try DatabaseQueue()
        for queue in [released, upgraded] {
            try Schema.migrator.migrate(queue, upTo: Schema.deletionEvidenceMigration)
            try fill(queue, seed: seed)
        }
        let clock = TestClock()
        let store = try PhoneStore(writer: upgraded, clock: clock.function, zoneFilter: ZoneFilter(), fault: nil)
        #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
        #expect(try contents(upgraded) == contents(released), "the upgrade leaves the history as it was")

        for offset in [0, 1, 60_000, 119_999, 120_000, -Self.weekMs, -Self.weekMs + 120_000, Self.weekMs] {
            let nowMs = Self.baseMs + offset
            clock.set(Date(storeMilliseconds: nowMs))
            for id in 1...(Self.rows + 1) {
                let expected = try await released.write { db in
                    try ReleasedDeadline.landing(beforeDelete: id, nowMs: nowMs, db)
                }
                let actual = try await store.landingDeadline(beforeDelete: id)
                #expect(actual?.storeMilliseconds == expected, "seed \(seed), offset \(offset), id \(id)")
            }
            #expect(try contents(upgraded) == contents(released), "seed \(seed), offset \(offset)")
        }
    }

    @Test(arguments: 0..<24 as Range<UInt64>)
    func deleteRepliesMatchTheReleasedStatements(seed: UInt64) async throws {
        let released = try DatabaseQueue()
        let upgraded = try DatabaseQueue()
        for queue in [released, upgraded] {
            try Schema.migrator.migrate(queue, upTo: Schema.deletionEvidenceMigration)
            try fill(queue, seed: seed)
        }
        let clock = TestClock()
        let store = try PhoneStore(writer: upgraded, clock: clock.function, zoneFilter: ZoneFilter(), fault: nil)
        let deletes = try await released.read { db in
            try Int64.fetchAll(db, sql: "SELECT id FROM outbox_operation WHERE kind = 'delete' ORDER BY id")
        }
        for offset in [0, 119_999, -Self.weekMs, -Self.weekMs + 120_000, Self.weekMs] {
            let nowMs = Self.baseMs + offset
            clock.set(Date(storeMilliseconds: nowMs))
            for id in deletes {
                for queue in [released, upgraded] {
                    try await queue.write { db in
                        try db.execute(sql: "UPDATE outbox_operation SET state = 'in_flight' WHERE id = ?", arguments: [id])
                    }
                }
                let expected = try await released.write { db in
                    try ReleasedDeadline.acknowledge(id, hubDeleted: 1, nowMs: nowMs, db)
                }
                let actual = try await store.acknowledgeDelete(id, hubDeleted: 1)
                #expect(actual?.storeMilliseconds == expected, "seed \(seed), offset \(offset), id \(id)")
            }
            #expect(try contents(upgraded) == contents(released), "seed \(seed), offset \(offset)")
        }
    }

    /// The app never runs ANALYZE, so neither does this.
    @Test func theLandingStatementsSearchTheIndex() async throws {
        let store = try PhoneStore.inMemory()
        let delete = try await store.deleteLocally(.day(day2)).id.rawValue
        try await store.markInFlight(delete)
        let asked = try await DeadlineIndex.statements(store) {
            _ = try await store.landingDeadline(beforeDelete: delete)
        }
        let replied = try await DeadlineIndex.statements(store) {
            _ = try await store.acknowledgeDelete(delete, hubDeleted: 0)
        }
        for statements in [asked, replied] {
            try #require(statements.count == 3, "the sentinel update, the clock correction and the maximum")
            for statement in statements {
                let plan = try DeadlineIndex.plan(statement, store)
                #expect(plan.contains(Schema.landingIndex), "\(plan)")
                for scan in ["SCAN outbox_operation", "SCAN b", "SCAN d", "outbox_operation_acked"] {
                    #expect(!plan.contains(scan), "\(plan)")
                }
            }
        }
    }

    /// Counts every step SQLite takes on the store's connection into `steps`; nil stops counting.
    private func count(into steps: UnsafeMutablePointer<Int>?, _ store: PhoneStore) {
        store.writer.writeWithoutTransaction { db in
            guard let steps else { return sqlite3_progress_handler(db.sqliteConnection, 0, nil, nil) }
            sqlite3_progress_handler(db.sqliteConnection, 1, { pointer in
                pointer?.assumingMemoryBound(to: Int.self).pointee += 1
                return 0
            }, steps)
        }
    }

    /// SQLite's steps for a held and a confirming reply and a deadline read, behind `history` acknowledged batches
    /// with ended windows and as many without one.
    private func steps(history: Int) async throws -> [Int] {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        let nowMs = clock.now.storeMilliseconds
        try await store.writer.write { db in
            try db.execute(sql: """
                WITH RECURSIVE numbers(n) AS (VALUES (1) UNION ALL SELECT n + 1 FROM numbers WHERE n < ?)
                INSERT INTO outbox_operation (kind, state, created_ms, acked_ms, landing_until_ms)
                SELECT 'batch', 'acknowledged', n, n, CASE WHEN n % 2 = 0 THEN ? - n END FROM numbers
                """, arguments: [history * 2, nowMs])
            try db.execute(sql: """
                INSERT INTO outbox_operation (kind, state, created_ms, landing_until_ms)
                VALUES ('batch', 'in_flight', ?, ?)
                """, arguments: [nowMs, nowMs + 60_000])
        }
        let delete = try await store.deleteLocally(.day(day2)).id.rawValue
        // By hand: `markInFlight` refuses a delete while the batch ahead of it still waits.
        try await store.writer.write { db in
            try db.execute(sql: "UPDATE outbox_operation SET state = 'in_flight' WHERE id = ?", arguments: [delete])
        }
        let counter = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        counter.initialize(to: 0)
        defer { counter.deallocate() }
        func counted(_ work: () async throws -> Void) async throws -> Int {
            counter.pointee = 0
            count(into: counter, store)
            defer { count(into: nil, store) }
            try await work()
            return counter.pointee
        }
        let held = try await counted {
            let wait = try await store.acknowledgeDelete(delete, hubDeleted: 0)
            #expect(wait != nil)
        }
        let read = try await counted {
            let deadline = try await store.landingDeadline(beforeDelete: delete)
            #expect(deadline != nil)
        }
        clock.set(clock.now.addingTimeInterval(60))
        let confirmed = try await counted {
            let wait = try await store.acknowledgeDelete(delete, hubDeleted: 1)
            #expect(wait == nil)
        }
        return [held, read, confirmed]
    }

    @Test func endedWindowsAndAcknowledgedBatchesCostNothingMore() async throws {
        let short = try await steps(history: 100)
        let long = try await steps(history: 5000)
        for (few, many) in zip(short, long) { #expect(many < few + 100, "\(short) then \(long)") }
    }
}
