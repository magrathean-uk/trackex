import Foundation
import GRDB
import SQLite3
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// Which pending rows form a managed upload (`ManagedInputRows.formCohort`), checked against the rule written out
/// over plain arrays. Synthetic positions only.
@Suite struct OutboxCohortTests {
    enum State { case waiting, batched, held, uploaded }

    struct Seed {
        var cohort: Int?
        var imported = false
        var state = State.waiting
        var live: Bool { !imported }
    }

    private static func position(_ cohort: Int) -> HubRecoveryPosition {
        HubRecoveryPosition(identity: "synthetic-hub", generation: 1, revision: UInt64(4 + cohort))
    }

    /// Point ids are 1, 2, … in seed order.
    private func store(_ seeds: [Seed]) async throws -> PhoneStore {
        let store = try PhoneStore.inMemory()
        try await store.writer.write { db in
            try db.execute(sql: "INSERT INTO outbox_operation (kind, state, created_ms) VALUES ('batch', 'queued', 0)")
            let batch = db.lastInsertedRowID
            for (index, seed) in seeds.enumerated() {
                let point = makePoint(Double(index), metresNorth: Double(index), source: seed.imported ? .gpx : .phone)
                let id = try #require(try PointRows.insert(point, db))
                try ManagedInputRows.record(id, position: seed.cohort.map(Self.position), db)
                guard seed.state != .uploaded else { continue }
                try db.execute(sql: "INSERT INTO pending_upload (point_id, batch_id) VALUES (?, ?)",
                               arguments: [id, seed.state == .batched ? batch : nil])
                if seed.state == .held {
                    // A missing operation holds the row.
                    try db.execute(sql: """
                        INSERT INTO area_delete_hold (point_id, operation_id, removed_gap) VALUES (?, 999, 0)
                        """, arguments: [id])
                }
            }
        }
        return store
    }

    private func expected(_ seeds: [Seed], limit: Int, window: Int) -> [Int64]? {
        let waiting = seeds.indices.filter { seeds[$0].state == .waiting }
        let newest = Array(waiting.suffix(window))
        guard let anchor = newest.first(where: { seeds[$0].live }) ?? waiting.first else { return nil }
        let cohort = seeds[anchor].cohort
        var chosen = Array(newest.filter { seeds[$0].live && seeds[$0].cohort == cohort }.prefix(limit))
        let pool = cohort == nil ? Array(waiting.prefix(max(limit, window))) : waiting
        let rest = pool.filter { seeds[$0].cohort == cohort }.prefix(limit)
        chosen += rest.filter { !chosen.contains($0) }.prefix(limit - chosen.count)
        return chosen.map { Int64($0) + 1 }
    }

    private static func seeds(_ count: Int = 60, _ make: (Int) -> Seed) -> [Seed] { (0..<count).map(make) }

    private static func mixed(_ index: Int) -> Seed {
        var seed = Seed(cohort: 0, imported: index % 4 == 0)
        if index % 5 == 0 { seed.cohort = 1 }
        if index % 7 == 0 { seed.cohort = nil }
        if index % 11 == 0 { seed.state = .batched }
        if index % 9 == 0 { seed.state = .uploaded }
        return seed
    }

    static let cases: [String: [Seed]] = [
        "sparse": seeds { Seed(cohort: 0, state: $0 < 55 ? .uploaded : .waiting) },
        "stranded": seeds { Seed(cohort: 0, state: $0 == 0 || $0 >= 55 ? .waiting : .uploaded) },
        "mixed": seeds(60, mixed),
        // The two ordered reads take turns: waiting rows of one cohort between uploaded rows of the other.
        "interleaved": seeds { Seed(cohort: $0 % 3 == 0 ? 1 : 0, state: $0 % 2 == 0 ? .waiting : .uploaded) },
        "behindAnother": seeds { Seed(cohort: $0 < 40 ? 1 : 0, imported: $0 < 40 || $0 % 5 == 0) },
        "legacy": seeds { Seed(cohort: $0 % 13 == 12 ? 0 : nil, imported: $0 % 3 == 0) },
        "legacyAhead": seeds { Seed(cohort: $0 < 30 ? 0 : nil, imported: $0 < 40) },
        "priority": seeds { Seed(cohort: $0 % 8 == 3 ? 1 : 0, imported: $0 < 40) },
        "held": seeds { Seed(cohort: $0 % 10 == 9 ? 1 : 0, imported: $0 % 4 == 1,
                             state: $0 < 20 || $0 % 6 == 0 ? .held : .waiting) },
        "allHeld": seeds(20) { _ in Seed(cohort: 0, state: .held) },
        "empty": []
    ]

    @Test(arguments: OutboxCohortTests.cases.keys.sorted())
    func membershipAndOrderFollowTheRule(name: String) async throws {
        let seeds = try #require(Self.cases[name])
        let store = try await store(seeds)
        for (limit, window) in [(1, 1), (4, 8), (10, 5), (25, 20), (1000, 20_000)] {
            let found = try await store.writer.write { db in
                try ManagedInputRows.formCohort(limit: limit, liveScanWindow: window, db)
            }
            #expect(found == expected(seeds, limit: limit, window: window), "\(name) \(limit) \(window)")
        }
    }

    /// Both cohort reads seek the cohort's index and follow it in order, so neither sorts the cohort. A dense cohort is
    /// read in step with the queue: one seek for each read, not one for each row.
    @Test func positionedRowsAreReadInIndexOrderWithoutASort() async throws {
        let store = try await store((0..<60).map { _ in Seed(cohort: 0) })
        let reads = Mutex<[String]>([])
        try await store.writer.write { db in
            db.trace { event in
                guard case .statement(let statement) = event,
                      statement.sql.contains("INDEXED BY point_input_cohort") else { return }
                reads.withLock { $0.append(statement.expandedSQL) }
            }
            _ = try ManagedInputRows.formCohort(limit: 10, liveScanWindow: 5, db)
            db.trace(options: [])
        }
        let statements = reads.withLock { $0 }
        #expect(statements.count == 2)
        for sql in statements {
            let plan = try await store.writer.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)").map { $0["detail"] as String }
            }
            #expect(plan.contains { $0.contains("point_input_cohort") && $0.contains("point_id>?") }, "\(plan)")
            #expect(!plan.contains { $0.contains("TEMP B-TREE") }, "\(plan)")
        }
    }

    private func count(into steps: UnsafeMutablePointer<Int>?, _ store: PhoneStore) throws {
        try store.writer.write { db in
            guard let steps else { return sqlite3_progress_handler(db.sqliteConnection, 0, nil, nil) }
            sqlite3_progress_handler(db.sqliteConnection, 1, { pointer in
                pointer?.assumingMemoryBound(to: Int.self).pointee += 1
                return 0
            }, steps)
        }
    }

    private func work(backlog: Int) async throws -> Int {
        let store = try await store((0..<backlog).map { _ in Seed(cohort: 0) })
        let steps = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        steps.initialize(to: 0)
        defer { steps.deallocate() }
        try count(into: steps, store)
        let found = try await store.writer.write { try ManagedInputRows.formCohort(limit: 10, liveScanWindow: 5, $0) }
        try count(into: nil, store)
        #expect(found?.count == 10)
        return steps.pointee
    }

    /// Ordered by the queue's key, the second read sorted the whole cohort to keep ten.
    @Test func theCostOfAPositionedBatchDoesNotGrowWithTheBacklog() async throws {
        let short = try await work(backlog: 200)
        let long = try await work(backlog: 4000)
        #expect(long <= short + 100)
    }
}
