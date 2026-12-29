import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// #90: an append saves the main value alone, however many sealed batches wait. These tests hold its behaviour; they
/// measure no time or allocation. Synthetic points only.
@Suite struct WatchQueueAppendsTests {
    private func sealed(_ count: Int) async throws -> (queue: WatchBatchQueue, persistence: MemoryPersistence) {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        for second in 0..<count {
            try await queue.append([watchPoint(second)])
            try await queue.seal()
        }
        return (queue, persistence)
    }

    private func state(_ second: Int) -> ZoneFilterState {
        ZoneFilterState(previousRaw: watchPoint(second), held: watchPoint(second))
    }

    @Test(arguments: [0, 5, 500])
    func appendsWriteOnlyTheMainValue(batches: Int) async throws {
        let (queue, persistence) = try await sealed(batches)
        let before = (persistence.mainWrites, persistence.batchWrites, persistence.highWaterWrites)
        for second in 1000..<1010 {
            try await queue.append([watchPoint(second)])
            try await queue.append([], filterState: state(second))
            // Unchanged, so not written.
            try await queue.append([], filterState: state(second))
        }
        #expect(persistence.mainWrites == before.0 + 20)
        #expect(persistence.batchWrites == before.1 && persistence.highWaterWrites == before.2)
        #expect(await queue.unacknowledgedSeqs.count == batches)
        #expect(await queue.pendingPointCount == 10)
    }

    @Test func aFailedAppendChangesNothingAndCanBeRepeated() async throws {
        let (queue, persistence) = try await sealed(5)
        persistence.setFailSaves(true)
        await #expect(throws: ScriptedFailure.self) { try await queue.append([watchPoint(10)]) }
        await #expect(throws: ScriptedFailure.self) { try await queue.append([watchPoint(11)], filterState: state(12)) }
        #expect(await queue.pendingPointCount == 0)
        persistence.setFailSaves(false)
        try await queue.append([watchPoint(11)], filterState: state(12))

        // The app ends before the tracker saves its own copy: the queue's checkpoint wins.
        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(await reopened.filterState(orStored: state(11)) == state(12))
        #expect(await reopened.pendingPointCount == 1)
        #expect(await reopened.unacknowledgedSeqs == [1, 2, 3, 4, 5])
    }

    @Test func anOwedBreakWaitsThroughCheckpointsAndARestart() async throws {
        let (queue, persistence) = try await sealed(5)
        try await queue.reconcile(zones: [ZoneCircle(centre: watchPoint(100).coordinate, radiusMetres: 20)])
        try await queue.append([watchPoint(100)])
        try await queue.append([], filterState: state(101))
        let reopened = try WatchBatchQueue(persistence: persistence)
        try await reopened.append([watchPoint(200)])
        #expect(try await reopened.seal().flatMap(\.points).map(\.breakBefore) == [true])
    }
}
