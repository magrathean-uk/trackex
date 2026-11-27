import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// #154: sealed batches are stored apart from the pending points and the filter checkpoint, and a queue file from
/// build 14 and earlier migrates without losing or reordering anything. Synthetic points only.
/// The main value as build 14 wrote it: the sealed batches inline.
private struct LegacyMain: Codable {
    var installID: UUID
    var lastSeq: Int
    var pending: [Point]
    var unacknowledged: [LegacyBatch]
    var filter: LegacyFilter?
}

private struct LegacyBatch: Codable {
    var seq: Int
    var points: [Point]
}

private struct LegacyFilter: Codable {
    var previousRaw: Point?
    var previousRawInside: Bool
    var held: Point?
    var consumedThrough: Int64?
}

@Suite struct WatchQueueStorageTests {
    private let installID = UUID(uuidString: "00000000-0000-0000-0000-000000000154")!

    /// Batch 1 was acknowledged; 2 and 3 wait, one point is pending and the filter holds a fix.
    private func legacy() throws -> Data {
        try JSONEncoder().encode(LegacyMain(
            installID: installID, lastSeq: 3, pending: [watchPoint(30)],
            unacknowledged: [
                LegacyBatch(seq: 2, points: [watchPoint(10), watchPoint(11)]),
                LegacyBatch(seq: 3, points: [watchPoint(20)])
            ],
            filter: LegacyFilter(previousRaw: watchPoint(31), previousRawInside: false, held: watchPoint(31), consumedThrough: nil)))
    }

    private func mainValue(_ persistence: MemoryPersistence) throws -> [String: Any] {
        let data = try #require(try persistence.load())
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func savingAFixNeverRewritesASealedBatch() async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        for second in 0..<5 {
            try await queue.append([watchPoint(second)])
            try await queue.seal()
        }
        let writes = persistence.batchWrites
        #expect(writes == 5)
        let state = ZoneFilterState(previousRaw: watchPoint(100), previousRawInside: false, held: watchPoint(100))
        try await queue.append([watchPoint(99)], filterState: state)
        try await queue.append([], filterState: ZoneFilterState(previousRaw: watchPoint(101), held: watchPoint(101)))
        #expect(persistence.batchWrites == writes, "a fix and a checkpoint touch only the main value")
        #expect((try mainValue(persistence)["unacknowledged"] as? [Any])?.isEmpty == true)
        #expect(await queue.unacknowledgedSeqs == [1, 2, 3, 4, 5])
        #expect(persistence.storedBatchSeqs == [1, 2, 3, 4, 5])
    }

    @Test func aBuild14QueueMigratesWithoutLossOrReordering() async throws {
        let persistence = MemoryPersistence()
        persistence.setMain(try legacy())
        let queue = try WatchBatchQueue(persistence: persistence)
        #expect(await queue.installID == installID)
        #expect(await queue.lastSeq == 3)
        #expect(await queue.floor == 1)
        #expect(await queue.pendingPointCount == 1)
        #expect(queue.openedFilterState?.held?.timestamp == watchPoint(31).timestamp)
        let waiting = await queue.batchesToSend(outstanding: [])
        #expect(waiting.map(\.seq) == [2, 3])
        #expect(waiting.flatMap(\.points).map(\.timestamp) == [10, 11, 20].map { watchPoint($0).timestamp })
        #expect(persistence.storedBatchSeqs == [2, 3])
        #expect((try mainValue(persistence)["unacknowledged"] as? [Any])?.isEmpty == true)

        // Acknowledgement and resend work on the migrated state, also after a restart.
        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(await reopened.unacknowledgedSeqs == [2, 3])
        #expect(try await reopened.acknowledge(WatchAck(installID: installID, ackedSeq: 2)) == 1)
        #expect(try await reopened.seal().map(\.seq) == [4])
        #expect(await reopened.batchesToSend(outstanding: [4]).map(\.seq) == [3])
        #expect(persistence.storedBatchSeqs == [3, 4])
    }

    @Test(arguments: 0...2)
    func anInterruptedMigrationRunsAgain(writesBeforeExit: Int) async throws {
        let persistence = MemoryPersistence()
        persistence.setMain(try legacy())
        persistence.failWrites(after: writesBeforeExit)
        #expect(throws: ScriptedFailure.self) { _ = try WatchBatchQueue(persistence: persistence) }
        persistence.failWrites(after: nil)

        let queue = try WatchBatchQueue(persistence: persistence)
        #expect(await queue.installID == installID)
        #expect(await queue.lastSeq == 3)
        #expect(await queue.pendingPointCount == 1)
        #expect(queue.openedFilterState?.held?.timestamp == watchPoint(31).timestamp)
        let waiting = await queue.batchesToSend(outstanding: [])
        #expect(waiting.map(\.seq) == [2, 3])
        #expect(waiting.flatMap(\.points).map(\.timestamp) == [10, 11, 20].map { watchPoint($0).timestamp })
    }

    @Test func aSealInterruptedBeforeItsMainValueKeepsTheSequenceAndThePoints() async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        let state = ZoneFilterState(previousRaw: watchPoint(3), previousRawInside: false, held: watchPoint(3))
        try await queue.append([watchPoint(0), watchPoint(1), watchPoint(2)], filterState: state)
        persistence.failWrites(after: 1)
        await #expect(throws: ScriptedFailure.self) { try await queue.seal() }
        persistence.failWrites(after: nil)

        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(await reopened.lastSeq == 0)
        #expect(await reopened.pendingPointCount == 3)
        #expect(reopened.openedFilterState == state)
        #expect(persistence.storedBatchSeqs.isEmpty, "the batch a seal never returned is discarded")
        let sealed = try await reopened.seal()
        #expect(sealed.map(\.seq) == [1])
        #expect(sealed.flatMap(\.points).map(\.timestamp) == [0, 1, 2].map { watchPoint($0).timestamp })
    }

    @Test func anInterruptedAcknowledgementLeavesTheBatchesAboveTheFloor() async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        for second in 0..<3 {
            try await queue.append([watchPoint(second)])
            try await queue.seal()
        }
        let id = await queue.installID
        persistence.failWrites(after: 1)
        await #expect(throws: ScriptedFailure.self) { try await queue.acknowledge(WatchAck(installID: id, ackedSeq: 2)) }
        persistence.failWrites(after: nil)

        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(await reopened.unacknowledgedSeqs == [2, 3])
        #expect(await reopened.floor == 1)
        #expect(try await reopened.acknowledge(WatchAck(installID: id, ackedSeq: 2)) == 1)
        #expect(await reopened.unacknowledgedSeqs == [3])
    }
}
