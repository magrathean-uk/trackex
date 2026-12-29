import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// The pending points of a new or a split batch are assigned in groups (`PhoneStore.assign`): the same points as one by
/// one, and all or none of them.
@Suite struct BatchAssignmentTests {
    private func store(points: Int) async throws -> PhoneStore {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.commit(track(from: 0, count: points), origin: .phone, endOfStream: true)
        return store
    }

    /// The point ids of each batch, oldest point first, and those in none under 0.
    private func assigned(_ store: PhoneStore) async throws -> [Int64: [Int64]] {
        try await store.writer.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT point_id, COALESCE(batch_id, 0) AS batch FROM pending_upload ORDER BY point_id")
            return Dictionary(grouping: rows, by: { $0["batch"] }).mapValues { $0.map { $0["point_id"] } }
        }
    }

    /// Runs `body` and returns how many statements put rows in a batch.
    private func assignments(_ store: PhoneStore, _ body: () async throws -> Void) async throws -> Int {
        let count = Mutex(0)
        try await store.writer.write { db in
            db.trace { event in
                guard case .statement(let statement) = event, statement.sql.hasPrefix("UPDATE pending_upload SET batch_id") else { return }
                count.withLock { $0 += 1 }
            }
        }
        try await body()
        try await store.writer.write { db in db.trace(options: []) }
        return count.withLock { $0 }
    }

    /// Makes the assignment of one point fail, as a full disk does part way; nil lets it work again.
    private func refuse(_ point: Int64?, _ store: PhoneStore) async throws {
        try await store.writer.write { db in
            try db.execute(sql: "DROP TRIGGER IF EXISTS refuse_point")
            guard let point else { return }
            try db.execute(sql: """
                CREATE TRIGGER refuse_point BEFORE UPDATE OF batch_id ON pending_upload WHEN NEW.point_id = \(point)
                BEGIN SELECT RAISE(ABORT, 'refused'); END
                """)
        }
    }

    @Test(arguments: [(1, 1), (249, 1), (250, 1), (251, 2), (1000, 4)])
    func aBatchTakesTheOldestPointsInFewStatements(limit: Int, statements: Int) async throws {
        let store = try await store(points: 1100)
        let ids = try #require(try await assigned(store)[0])
        let used = try await assignments(store) {
            let batch = try await store.formBatch(limit: limit)
            #expect(batch?.pointCount == limit)
        }
        #expect(used == statements)
        let batch = try #require(try await store.operations().first).id
        #expect(try await assigned(store) == [batch: Array(ids.prefix(limit)), 0: Array(ids.dropFirst(limit))])
        #expect(try await store.batchPoints(batch).map(\.timestamp) == track(from: 0, count: limit).map(\.timestamp))
    }

    @Test func idsWithGapsAndNoIdsAtAll() async throws {
        let empty = try PhoneStore.inMemory()
        #expect(try await empty.formBatch() == nil)
        let store = try await store(points: 900)
        try await store.writer.write { db in try db.execute(sql: "DELETE FROM pending_upload WHERE point_id % 3 = 0") }
        let ids = try #require(try await assigned(store)[0])
        let batch = try #require(try await store.formBatch(limit: 501))
        #expect(try await assigned(store) == [batch.id: Array(ids.prefix(501)), 0: Array(ids.dropFirst(501))])
    }

    /// A full batch the hub refuses is halved until its budget is spent. The pieces of the first half go to the end of
    /// the refused batch's place, each piece keeps its own order, and no point is missing or sent twice.
    @Test func aRefusedFullBatchKeepsItsPointsThroughTheSplits() async throws {
        let store = try await store(points: 1000)
        let batch = try #require(try await store.formBatch())
        let body = try await store.batchPoints(batch.id)
        let used = try await assignments(store) {
            let split = try await store.splitRefusedBatch(batch.id, maxSplits: 2)
            #expect(split)
        }
        #expect(used == 4)
        let first = try #require(try await store.operations().first)
        #expect(try await store.splitRefusedBatch(first.id, maxSplits: 2))
        let pieces = try await store.operations()
        #expect(pieces.map(\.pointCount) == [500, 250, 250])
        #expect(try await store.splitRefusedBatch(pieces[0].id, maxSplits: 2) == false)
        var sent: [[Point]] = []
        for piece in pieces { sent.append(try await store.batchPoints(piece.id)) }
        #expect(sent == [Array(body[500...]), Array(body[..<250]), Array(body[250..<500])])
    }

    @Test func aFailureAfterSomeGroupsLeavesNoBatchAndARetryFormsTheSameOne() async throws {
        let store = try await store(points: 1000)
        let ids = try #require(try await assigned(store)[0])
        try await refuse(ids[600], store)
        await #expect(throws: DatabaseError.self) { try await store.formBatch() }
        #expect(try await store.operations().isEmpty)
        #expect(try await assigned(store) == [0: ids])

        try await refuse(nil, store)
        let batch = try #require(try await store.formBatch())
        #expect(batch.id == 1 && batch.pointCount == 1000)
        #expect(try await assigned(store) == [batch.id: ids])
    }

    @Test func aFailureInTheSecondHalfOfASplitLeavesTheRefusedBatchWhole() async throws {
        let store = try await store(points: 1000)
        let batch = try #require(try await store.formBatch())
        let before = try await assigned(store)
        try await refuse(before[batch.id]?[800], store)
        await #expect(throws: DatabaseError.self) { try await store.splitRefusedBatch(batch.id, maxSplits: 1) }
        #expect(try await store.operations() == [batch])
        #expect(try await assigned(store) == before)

        // The budget was not spent by the failed split.
        try await refuse(nil, store)
        #expect(try await store.splitRefusedBatch(batch.id, maxSplits: 1))
        #expect(try await store.operations().map(\.pointCount) == [500, 500])
    }
}
