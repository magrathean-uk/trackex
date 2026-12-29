import Foundation
import GRDB
import SQLite3
import Testing
import TrackexCore
@testable import TrackexStore

/// The newest pending points a map draws, read through the queue's key.
@Suite struct OutboxSelectionTests {
    /// `count` stored phone and Watch fixes, a second apart; those `pending` names wait for upload.
    private func store(points count: Int, pending: @escaping @Sendable (Int) -> Bool) async throws -> PhoneStore {
        let store = try PhoneStore.inMemory()
        try await store.writer.write { db in
            for index in 0..<count {
                let watch = index % 1000 == 7
                let point = makePoint(Double(index), metresNorth: Double(index), source: watch ? .watch : .phone)
                let id = try #require(try PointRows.insert(point, watchInstall: watch ? watchInstall.uuidString : nil, db))
                if pending(index) {
                    try db.execute(sql: "INSERT INTO pending_upload (point_id, batch_id) VALUES (?, NULL)", arguments: [id])
                }
            }
        }
        return store
    }

    @Test func anEmptyOrSparseQueueGivesItsNewestPointsInCommitOrder() async throws {
        let empty = try await store(points: 50) { _ in false }
        #expect(try await empty.recentPendingPoints(limit: 10).isEmpty)
        let sparse = try await store(points: 2000) { [1, 1007, 1999].contains($0) }
        let all = try await sparse.pendingPoints()
        #expect(all.count == 3)
        for limit in [-1, 0, 1, 2, 3, 4] {
            #expect(try await sparse.recentPendingPoints(limit: limit) == Array(all.suffix(max(0, limit))))
        }
    }

    @Test func fiftyThousandPendingPointsKeepTheirOrderAndWatchBreaks() async throws {
        let store = try await store(points: 50_100) { $0 >= 100 }
        try await store.writer.write { db in
            for after in [500, 30_000] {
                try db.execute(sql: "INSERT INTO watch_privacy_gap (watch_install, after_ms) VALUES (?, ?)",
                               arguments: [watchInstall.uuidString, makePoint(Double(after)).timestamp.storeMilliseconds])
            }
        }
        let all = try await store.pendingPoints()
        #expect(all.count == 50_000 && all.filter(\.breakBefore).count == 2)
        for limit in [0, 1, 20_500, 50_000, 60_000] {
            #expect(try await store.recentPendingPoints(limit: limit) == Array(all.suffix(limit)))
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

    private func work(history: Int, pending: @escaping @Sendable (Int) -> Bool, expected: Int) async throws -> Int {
        let store = try await store(points: history, pending: pending)
        let steps = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        steps.initialize(to: 0)
        defer { steps.deallocate() }
        try count(into: steps, store)
        let found = try await store.recentPendingPoints(limit: 100)
        try count(into: nil, store)
        #expect(found.count == expected)
        return steps.pointee
    }

    /// Read in the order of `point.id`, an empty or sparse queue walks the whole history.
    @Test func theCostDoesNotGrowWithTheUploadedHistory() async throws {
        let emptyShort = try await work(history: 200, pending: { _ in false }, expected: 0)
        let emptyLong = try await work(history: 5000, pending: { _ in false }, expected: 0)
        #expect(emptyLong <= emptyShort + 100)
        // Phone fixes only, so no Watch gap lookup is counted.
        let sparseShort = try await work(history: 200, pending: { $0 < 3 }, expected: 3)
        let sparseLong = try await work(history: 5000, pending: { $0 < 3 }, expected: 3)
        #expect(sparseLong <= sparseShort + 100)
    }
}
