import Foundation
import GRDB
import SQLite3
import Testing
import TrackexCore
@testable import TrackexStore

/// #86: what the candidate landing-window index costs and saves on a long outbox history. Opt in with
/// TRACKEX_DEADLINE_BENCH=1 and read the DEADLINE_BENCH lines. Times are those of the machine the test runs on and
/// say nothing about a phone. All rows are synthetic.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TRACKEX_DEADLINE_BENCH"] == "1"))
struct DeadlineCostTests {
    /// How many of the acknowledged batches once had a request with no reply. Their windows have ended, but nothing
    /// clears them, so they stay in the candidate index.
    enum Retries: Int, CaseIterable {
        case rare = 1000
        case frequent = 4
    }

    private static let history = 100_000
    private static let openWindows = 3
    private static let rounds = 25

    private struct Result {
        var indexBytes = 0
        var steps = 0
        var deadlines: [Date?] = []
    }

    /// Acknowledged batches, every `retries`th with an ended window, then a few waiting ones with open windows.
    private func fill(_ store: PhoneStore, retries: Retries, nowMs: Int64) throws -> [Int64] {
        try store.writer.write { db in
            try db.execute(sql: """
                WITH RECURSIVE numbers(n) AS (VALUES (1) UNION ALL SELECT n + 1 FROM numbers WHERE n < ?)
                INSERT INTO outbox_operation (kind, state, created_ms, acked_ms, handed_off, landing_until_ms)
                SELECT 'batch', 'acknowledged', n, n, 1, CASE WHEN n % ? = 0 THEN ? - 1 - n END FROM numbers
                """, arguments: [Self.history, retries.rawValue, nowMs])
            return try (0..<Self.openWindows).map { _ in
                try db.execute(sql: """
                    INSERT INTO outbox_operation (kind, state, created_ms, landing_until_ms)
                    VALUES ('batch', 'in_flight', ?, ?)
                    """, arguments: [nowMs, nowMs + 60_000])
                return db.lastInsertedRowID
            }
        }
    }

    private func execute(_ sql: String, _ arguments: StatementArguments, _ store: PhoneStore) throws {
        try store.writer.write { db in try db.execute(sql: sql, arguments: arguments) }
    }

    /// Database pages SQLite has written since the last call.
    private func pagesWritten(_ store: PhoneStore) throws -> Int {
        try store.writer.write { db in
            var current: Int32 = 0
            var high: Int32 = 0
            sqlite3_db_status(db.sqliteConnection, SQLITE_DBSTATUS_CACHE_WRITE, &current, &high, 1)
            return Int(current)
        }
    }

    /// Counts every step SQLite takes on the store's connection into `steps`; nil stops counting.
    private func count(into steps: UnsafeMutablePointer<Int>?, _ store: PhoneStore) throws {
        try store.writer.write { db in
            guard let steps else { return sqlite3_progress_handler(db.sqliteConnection, 0, nil, nil) }
            sqlite3_progress_handler(db.sqliteConnection, 1, { pointer in
                pointer?.assumingMemoryBound(to: Int.self).pointee += 1
                return 0
            }, steps)
        }
    }

    private func median(_ times: [Duration]) -> Duration { times.sorted()[times.count / 2] }

    private func timed<T>(_ times: inout [Duration], _ work: () async throws -> T) async throws -> T {
        let start = ContinuousClock.now
        let value = try await work()
        times.append(start.duration(to: .now))
        return value
    }

    /// Creates the candidate index and returns the bytes of its pages.
    private func build(_ store: PhoneStore, label: String) async throws -> Int {
        var times: [Duration] = []
        try await timed(&times) { try DeadlineIndex.create(store) }
        let bytes = try await store.writer.read { db in
            try Int.fetchOne(
                db, sql: "SELECT COALESCE(SUM(pgsize), 0) FROM dbstat WHERE name = ?",
                arguments: [DeadlineIndex.name]) ?? 0
        }
        print("DEADLINE_BENCH \(label) index_bytes=\(bytes) index_build=\(times[0])")
        return bytes
    }

    /// Delete latency: queued here, held while a window is open, confirmed once all have ended. Returns the waits.
    private func deleteLatency(_ store: PhoneStore, clock: TestClock, label: String) async throws -> [Date?] {
        let now = clock.now
        var waits: [Date?] = []
        var queued: [Duration] = []
        var held: [Duration] = []
        var confirmed: [Duration] = []
        for round in 1...Self.rounds {
            clock.set(now)
            let day = try #require(LocalDay(String(format: "2025-01-%02d", round)))
            let id = try await timed(&queued) { try await store.deleteLocally(.day(day)) }.id.rawValue
            try execute("UPDATE outbox_operation SET state = 'in_flight' WHERE id = ?", [id], store)
            let until = try await timed(&held) { try await store.acknowledgeDelete(id, hubDeleted: 0) }
            #expect(until == now.addingTimeInterval(PhoneStore.landingWindow))
            waits.append(until)
            clock.set(now.addingTimeInterval(PhoneStore.landingWindow))
            let done = try await timed(&confirmed) { try await store.acknowledgeDelete(id, hubDeleted: 1) }
            #expect(done == nil)
        }
        print("""
            DEADLINE_BENCH \(label) delete_queued=\(median(queued)) delete_held=\(median(held)) \
            delete_confirmed=\(median(confirmed))
            """)
        return waits
    }

    /// One database for one profile and variant.
    private struct Run {
        let store: PhoneStore
        let clock: TestClock
        /// The waiting batches with open windows.
        let open: [Int64]
        /// The delete behind them, in flight.
        let delete: Int64
        let label: String
    }

    /// The steady state: neither update finds a row, and the maximum is one of the open windows.
    private func steadyState(_ run: Run) async throws -> (steps: Int, deadline: Date?) {
        let steps = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        steps.initialize(to: 0)
        defer { steps.deallocate() }
        try count(into: steps, run.store)
        let deadline = try await run.store.landingDeadline(beforeDelete: run.delete)
        try count(into: nil, run.store)
        #expect(deadline == run.clock.now.addingTimeInterval(60))
        var times: [Duration] = []
        for _ in 0..<Self.rounds {
            _ = try await timed(&times) { try await run.store.landingDeadline(beforeDelete: run.delete) }
        }
        print("DEADLINE_BENCH \(run.label) deadline_steps=\(steps.pointee) deadline=\(median(times))")
        return (steps.pointee, deadline)
    }

    /// The maximum on its own, as the store runs it and, with the index, as a hinted query would.
    private func maximum(_ run: Run, indexed: Bool) async throws {
        let statements = try await DeadlineIndex.statements(run.store, beforeDelete: run.delete)
        let plain = try #require(statements.first { $0.contains("SELECT MAX(") })
        var queries = [("max", plain)]
        if indexed {
            let hinted = plain.replacingOccurrences(
                of: "outbox_operation b,", with: "outbox_operation b INDEXED BY \(DeadlineIndex.name),")
            try #require(hinted != plain)
            queries.append(("hinted_max", hinted))
        }
        let expected = run.clock.now.addingTimeInterval(60).storeMilliseconds
        for (name, sql) in queries {
            var times: [Duration] = []
            for _ in 0..<Self.rounds {
                let value = try await timed(&times) {
                    try await run.store.writer.read { db in try Int64.fetchOne(db, sql: sql) }
                }
                #expect(value == expected)
            }
            let plan = try DeadlineIndex.plan(sql, run.store)
            print("DEADLINE_BENCH \(run.label) \(name)=\(median(times)) plan=[\(plan)]")
        }
    }

    /// A first window written by a request with no reply.
    private func windowWrite(_ run: Run) async throws {
        var times: [Duration] = []
        var pages = 0
        for _ in 0..<Self.rounds {
            try execute(
                "UPDATE outbox_operation SET handed_off = 1, landing_until_ms = NULL WHERE id = ?",
                [run.open[0]], run.store)
            _ = try pagesWritten(run.store)
            try await timed(&times) { try await run.store.releaseHandoff(run.open[0]) }
            pages += try pagesWritten(run.store)
        }
        print("DEADLINE_BENCH \(run.label) window_write=\(median(times)) pages=\(pages) over=\(Self.rounds)")
    }

    /// The two updates when they do have rows: the legacy sentinel, then a clock that was a week ahead.
    private func updatesWithRows(_ run: Run) async throws {
        let lowered = run.clock.now.addingTimeInterval(PhoneStore.landingWindow)
        let weekAhead = run.clock.now.addingTimeInterval(7 * 86_400).storeMilliseconds
        for (name, stored) in [("sentinel", Int64(-1)), ("correction", weekAhead)] {
            var times: [Duration] = []
            var pages = 0
            for _ in 0..<Self.rounds {
                for id in run.open {
                    try execute(
                        "UPDATE outbox_operation SET landing_until_ms = ? WHERE id = ?", [stored, id], run.store)
                }
                _ = try pagesWritten(run.store)
                let until = try await timed(&times) {
                    try await run.store.landingDeadline(beforeDelete: run.delete)
                }
                pages += try pagesWritten(run.store)
                #expect(until == lowered)
            }
            print("DEADLINE_BENCH \(run.label) \(name)=\(median(times)) pages=\(pages) over=\(Self.rounds)")
        }
    }

    private func measure(retries: Retries, indexed: Bool) async throws -> Result {
        let database = try TempDatabase()
        let clock = TestClock()
        let store = try database.open(clock: clock)
        let open = try fill(store, retries: retries, nowMs: clock.now.storeMilliseconds)
        let schema = try DeadlineIndex.schema(store)
        let label = "retries=\(retries) indexed=\(indexed)"
        var result = Result()
        if indexed { result.indexBytes = try await build(store, label: label) }

        let delete = try await store.deleteLocally(.day(day2)).id.rawValue
        try execute("UPDATE outbox_operation SET state = 'in_flight' WHERE id = ?", [delete], store)
        let run = Run(store: store, clock: clock, open: open, delete: delete, label: label)
        let steady = try await steadyState(run)
        result.steps = steady.steps
        result.deadlines.append(steady.deadline)
        try await maximum(run, indexed: indexed)
        try await windowWrite(run)
        try await updatesWithRows(run)
        result.deadlines += try await deleteLatency(store, clock: clock, label: label)

        if indexed { try DeadlineIndex.drop(store) }
        #expect(try DeadlineIndex.schema(store) == schema)
        #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
        try store.close()
        return result
    }

    @Test func theCandidateIndexAgainstTheReleasedSchema() async throws {
        var bytes: [Retries: Int] = [:]
        for retries in Retries.allCases {
            let baseline = try await measure(retries: retries, indexed: false)
            let indexed = try await measure(retries: retries, indexed: true)
            #expect(indexed.deadlines == baseline.deadlines)
            // Fewer steps because neither update reads the whole history any more.
            #expect(indexed.steps < baseline.steps)
            bytes[retries] = indexed.indexBytes
        }
        let rare = try #require(bytes[.rare])
        let frequent = try #require(bytes[.frequent])
        #expect(rare < frequent)
    }
}
