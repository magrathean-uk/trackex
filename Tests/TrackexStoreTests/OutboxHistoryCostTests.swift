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

    /// Steps to form the batch of two points with no recorded hub position, one at each end of `backlog` managed rows.
    private func workOfASparseUnpositionedBatch(backlog: Int) async throws -> Int {
        let store = try PhoneStore.inMemory()
        let position = HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5)
        let oldest = track(from: 0, count: 1, source: .gpx)
        let live = track(from: 100_000, count: 1, source: .phone)
        _ = try await store.pointSink.commit(oldest, origin: .gpx(routeID: "a"), endOfStream: true)
        _ = try await store.pointSink(managedInputPosition: { position })
            .commit(track(from: 1000, count: backlog, source: .gpx), origin: .gpx(routeID: "b"), endOfStream: true)
        _ = try await store.pointSink.commit(live, origin: .phone, endOfStream: true)

        let steps = UnsafeMutablePointer<Int>.allocate(capacity: 1)
        steps.initialize(to: 0)
        defer { steps.deallocate() }
        try count(into: steps, store)
        let batch = try #require(try await store.formBatch(limit: 10, liveScanWindow: 50))
        try count(into: nil, store)
        #expect(try await store.batchPoints(batch.id) == oldest + live)
        #expect(try await store.managedInputPosition(for: batch.id) == nil)
        return steps.pointee
    }

    /// #207: a missing position has no index entry, so without a window the whole backlog is read under the write lock.
    @Test func theCostOfASparseUnpositionedBatchDoesNotGrowWithTheManagedBacklog() async throws {
        let short = try await workOfASparseUnpositionedBatch(backlog: 200)
        let long = try await workOfASparseUnpositionedBatch(backlog: 2000)
        #expect(long <= short + 100)
    }

    /// #207: when no point has a position, reading stops at the full batch and not at the end of the window.
    @Test func theCostOfADenseUnpositionedBatchDoesNotGrowWithTheWindow() async throws {
        let store = try PhoneStore.inMemory()
        _ = try await store.pointSink
            .commit(track(from: 0, count: 2000, source: .gpx), origin: .gpx(routeID: "a"), endOfStream: true)
        func work(window: Int) throws -> Int {
            let steps = UnsafeMutablePointer<Int>.allocate(capacity: 1)
            steps.initialize(to: 0)
            defer { steps.deallocate() }
            try count(into: steps, store)
            let found = try store.writer.write { try ManagedInputRows.oldestUnpositioned(limit: 10, scanWindow: window, $0) }
            try count(into: nil, store)
            #expect(found == Array(1...10))
            return steps.pointee
        }
        let narrow = try work(window: 50)
        let wide = try work(window: 2000)
        #expect(wide <= narrow + 100)
    }
}
