import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// #86: a candidate index for the landing-window statements. It exists only in test databases, never in a migration.
enum DeadlineIndex {
    static let name = "bench_outbox_landing"

    static func create(_ store: PhoneStore) throws {
        try store.writer.write { db in
            try db.execute(sql: """
                CREATE INDEX \(name) ON outbox_operation(landing_until_ms) WHERE landing_until_ms IS NOT NULL
                """)
        }
    }

    static func drop(_ store: PhoneStore) throws {
        try store.writer.write { db in try db.execute(sql: "DROP INDEX \(name)") }
    }

    static func schema(_ store: PhoneStore) throws -> [String] {
        try store.writer.read { db in
            try String.fetchAll(db, sql: "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY type, name")
        }
    }

    /// The statements naming `landing_until_ms` that one `landingDeadline` call runs, with their values bound in, so
    /// the plans are those of the store's own SQL and not of a copy of it.
    static func statements(_ store: PhoneStore, beforeDelete id: Int64) async throws -> [String] {
        let seen = Mutex<[String]>([])
        try await store.writer.write { db in
            db.trace { event in
                if case .statement(let statement) = event { seen.withLock { $0.append(statement.expandedSQL) } }
            }
        }
        _ = try await store.landingDeadline(beforeDelete: id)
        try await store.writer.write { db in db.trace(options: []) }
        return seen.withLock { $0.filter { $0.contains("landing_until_ms") } }
    }

    static func plan(_ sql: String, _ store: PhoneStore) throws -> String {
        try store.writer.write { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)")
                .map { $0["detail"] as String }.joined(separator: "; ")
        }
    }
}

/// #86: the waits a delete observes are the same with and without the candidate index. Runs always; small.
@Suite struct DeadlinePlanTests {
    /// One store and its clock. Times are read and set in seconds after `noonDay1`.
    private struct Phone {
        let clock = TestClock()
        let store: PhoneStore

        init(indexed: Bool) throws {
            store = try PhoneStore.inMemory(clock: clock.function)
            if indexed { try DeadlineIndex.create(store) }
        }

        func at(_ seconds: TimeInterval) { clock.set(Date(timeIntervalSince1970: noonDay1 + seconds)) }

        func points(from start: TimeInterval, count: Int) async throws {
            _ = try await store.pointSink.commit(track(from: start, count: count), origin: .phone, endOfStream: true)
        }

        func batch(limit: Int = 100) async throws -> Int64 {
            try #require(try await store.formBatch(limit: limit)).id
        }

        /// A delete of a day with no points, so the batches ahead of it keep theirs.
        func delete() async throws -> Int64 {
            try await store.deleteLocally(.day(day2)).id.rawValue
        }

        /// A request that leaves and whose transport then ends with no reply.
        func unanswered(_ batch: Int64) async throws {
            _ = try store.withCurrentBatch(batch) { $0.count }
            try await store.cancelledHandoff(batch)
        }

        func deadline(_ delete: Int64) async throws -> TimeInterval? {
            try await store.landingDeadline(beforeDelete: delete).map { $0.timeIntervalSince1970 - noonDay1 }
        }

        func markAsLeftByAnEarlierBuild(_ batch: Int64) throws {
            try store.writer.write { db in
                try db.execute(
                    sql: "UPDATE outbox_operation SET landing_until_ms = -1 WHERE id = ?", arguments: [batch])
            }
        }
    }

    /// The sentinel migration 0021 leaves opens one window, which later reads do not move.
    private func legacySentinel(indexed: Bool) async throws -> [TimeInterval?] {
        let phone = try Phone(indexed: indexed)
        try await phone.points(from: 0, count: 2)
        let batch = try await phone.batch()
        try await phone.store.markInFlight(batch)
        try phone.markAsLeftByAnEarlierBuild(batch)
        let delete = try await phone.delete()
        var seen = [try await phone.deadline(delete)]
        phone.at(60)
        seen.append(try await phone.deadline(delete))
        phone.at(120)
        seen.append(try await phone.deadline(delete))
        return seen
    }

    /// A window stored while the clock was a week ahead is lowered once the clock is right.
    private func clockCorrection(indexed: Bool) async throws -> [TimeInterval?] {
        let phone = try Phone(indexed: indexed)
        try await phone.points(from: 0, count: 2)
        let batch = try await phone.batch()
        try await phone.store.markInFlight(batch)
        phone.at(7 * 86_400)
        try await phone.unanswered(batch)
        phone.at(0)
        let delete = try await phone.delete()
        var seen = [try await phone.deadline(delete)]
        phone.at(60)
        seen.append(try await phone.deadline(delete))
        phone.at(120)
        seen.append(try await phone.deadline(delete))
        return seen
    }

    /// An answered request opens no window. An unanswered one still holds the delete after a later refusal.
    private func refusals(indexed: Bool) async throws -> [TimeInterval?] {
        let phone = try Phone(indexed: indexed)
        try await phone.points(from: 0, count: 2)
        let batch = try await phone.batch()
        try await phone.store.markInFlight(batch)
        _ = try phone.store.withCurrentBatch(batch) { $0.count }
        try await phone.store.releaseHandoff(batch, mayLand: false)
        let delete = try await phone.delete()
        var seen = [try await phone.deadline(delete)]
        _ = try phone.store.withCurrentBatch(batch) { $0.count }
        try await phone.store.releaseHandoff(batch)
        phone.at(10)
        _ = try phone.store.withCurrentBatch(batch) { $0.count }
        try await phone.store.releaseHandoff(batch, mayLand: false)
        try await phone.store.quarantine(batch, errorCode: "invalid_body")
        seen.append(try await phone.deadline(delete))
        return seen
    }

    /// Batches sent again or split get ids above the delete's but keep their place ahead of it. A batch formed after
    /// the delete never holds it.
    private func reordering(indexed: Bool) async throws -> [TimeInterval?] {
        let phone = try Phone(indexed: indexed)
        try await phone.points(from: 0, count: 4)
        _ = try await phone.batch(limit: 2)
        let refused = try await phone.batch()
        let delete = try await phone.delete()
        try await phone.points(from: 1000, count: 2)
        let later = try await phone.batch()
        try await phone.unanswered(refused)
        phone.at(30)
        try await phone.unanswered(later)
        var seen = [try await phone.deadline(delete)]

        try await phone.store.quarantine(refused, errorCode: "invalid_body")
        #expect(try await phone.store.requeueQuarantined() == 1)
        seen.append(try await phone.deadline(delete))
        let again = try #require(try await phone.store.operations().first { $0.id > later }).id
        phone.at(40)
        try await phone.unanswered(again)
        seen.append(try await phone.deadline(delete))

        #expect(try await phone.store.splitRefusedBatch(again))
        let half = try #require(try await phone.store.operations().first { $0.id > again }).id
        phone.at(50)
        try await phone.unanswered(half)
        seen.append(try await phone.deadline(delete))
        return seen
    }

    /// While a background task holds a batch there is no deadline, and the delete cannot be claimed. A window opens
    /// when the task is found gone, or when it is cancelled after a rescue confirmed the batch.
    private func outstandingTask(indexed: Bool, rescued: Bool) async throws -> [TimeInterval?] {
        let phone = try Phone(indexed: indexed)
        try await phone.points(from: 0, count: 2)
        let batch = try await phone.batch()
        try await phone.store.markInFlight(batch)
        _ = try phone.store.withCurrentBatch(batch) { $0.count }
        let delete = try await phone.delete()
        try await phone.store.settleHandoffs(live: [batch])
        var seen = [try await phone.deadline(delete)]
        await #expect(throws: StoreError.operationNotAvailable(delete)) { try await phone.store.markInFlight(delete) }
        phone.at(20)
        if rescued {
            try await phone.store.acknowledgeBatch(batch)
            try await phone.store.cancelledHandoff(batch)
        } else {
            try await phone.store.settleHandoffs(live: [])
            try await phone.store.acknowledgeBatch(batch)
        }
        seen.append(try await phone.deadline(delete))

        try await phone.store.markInFlight(delete)
        let held = try await phone.store.acknowledgeDelete(delete, hubDeleted: 0)
        seen.append(held.map { $0.timeIntervalSince1970 - noonDay1 })
        phone.at(140)
        #expect(try await phone.store.acknowledgeDelete(delete, hubDeleted: 1) == nil)
        #expect(try await phone.store.operation(delete)?.state == .acknowledged)
        return seen
    }

    @Test(arguments: [false, true])
    func aDeleteWaitsTheSameWithAndWithoutTheCandidateIndex(indexed: Bool) async throws {
        #expect(try await legacySentinel(indexed: indexed) == [120, 120, nil], "legacy sentinel")
        #expect(try await clockCorrection(indexed: indexed) == [120, 120, nil], "clock correction")
        #expect(try await refusals(indexed: indexed) == [nil, 120], "refusals")
        #expect(try await reordering(indexed: indexed) == [120, 120, 160, 170], "reordering")
        #expect(try await outstandingTask(indexed: indexed, rescued: false) == [nil, 140, 140], "task gone")
        #expect(try await outstandingTask(indexed: indexed, rescued: true) == [nil, 140, 140], "task cancelled")
    }

    /// Opt in with TRACKEX_DEADLINE_BENCH=1. The app never runs ANALYZE, so neither does this.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRACKEX_DEADLINE_BENCH"] == "1"))
    func queryPlansOfTheDeadlineStatements() async throws {
        let store = try PhoneStore.inMemory()
        let delete = try await store.deleteLocally(.day(day2)).id.rawValue
        let schema = try DeadlineIndex.schema(store)
        for indexed in [false, true] {
            if indexed { try DeadlineIndex.create(store) }
            let statements = try await DeadlineIndex.statements(store, beforeDelete: delete)
            try #require(statements.count == 3, "the sentinel update, the clock correction and the maximum")
            let plans = try statements.map { try DeadlineIndex.plan($0, store) }
            for (statement, plan) in zip(statements, plans) {
                print("DEADLINE_PLAN indexed=\(indexed) plan=[\(plan)] sql=\(statement)")
            }
            for update in plans.prefix(2) {
                if indexed {
                    #expect(update.contains(DeadlineIndex.name))
                } else {
                    #expect(update.hasPrefix("SCAN outbox_operation"))
                }
            }
            // Without statistics SQLite keeps the kind index for the maximum, with or without the candidate.
            #expect(plans[2].contains("outbox_operation_acked"))
        }
        try DeadlineIndex.drop(store)
        #expect(try DeadlineIndex.schema(store) == schema)
    }
}
