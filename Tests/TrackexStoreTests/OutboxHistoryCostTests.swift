import Foundation
import GRDB
import SQLite3
import Testing
import TrackexCore
@testable import TrackexStore

/// Acknowledged batches stay in the outbox for good, so what every flush, Settings, the Import screen and the map ask
/// must not read through them.
@Suite struct OutboxHistoryCostTests {
    private func addAcknowledgedBatches(_ count: Int, to store: PhoneStore) throws {
        try store.writer.write { db in
            for index in 0..<count {
                try db.execute(
                    sql: "INSERT INTO outbox_operation (kind, state, created_ms, acked_ms) VALUES ('batch', 'acknowledged', ?, ?)",
                    arguments: [index, index])
            }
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

    private func work(history: Int) async throws -> Int {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink.importing(.gpx, title: "a.gpx")
            .commit(track(from: 0, count: 3, source: .gpx), origin: .gpx(routeID: "a#0"), endOfStream: true)
        let run = try #require(try await store.importRuns().first)
        try await store.undoImport(run.id)
        try addAcknowledgedBatches(history, to: store)

        let steps = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        steps.initialize(to: 0)
        defer { steps.deallocate() }
        try count(into: steps, store)
        let operation = try #require(try await store.operations().first)
        #expect(try await store.outboxStatus().pendingDeletions == 1)
        #expect(try await store.importRuns().first?.hubUndo == .pending)
        #expect(try await store.undoKeys(operation: operation.id)?.timestamps.count == 3)
        #expect(try await store.routeTileDeletionState().hasUnconfirmed)
        try await store.markInFlight(operation.id)
        try count(into: nil, store)
        return steps.pointee
    }

    @Test func theCostOfAFlushDoesNotGrowWithWhatTheHubAlreadyConfirmed() async throws {
        let short = try await work(history: 20)
        let long = try await work(history: 2000)
        #expect(long <= short + 100)
    }
}
