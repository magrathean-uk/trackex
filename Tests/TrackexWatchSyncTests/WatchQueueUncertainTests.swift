import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// A fix whose accuracy reaches into a zone is treated as inside it (`ZoneSet.withholds`, #164): the watch queue
/// keeps and sends none, also after a zone edit, a save that stopped part way and a restart. Synthetic points only.
@Suite struct WatchQueueUncertainTests {
    /// About 20 m around second 50: seconds 33 to 67 lie inside, and with 6 m accuracy 27 to 73 are withheld.
    private let zone = ZoneCircle(centre: watchPoint(50).coordinate, radiusMetres: 20)
    private var set: ZoneSet { ZoneSet(circles: [zone]) }

    private func queued(_ queue: WatchBatchQueue) async throws -> [Point] {
        let sent = await queue.batchesToSend(outstanding: []).flatMap(\.points)
        return sent + (try await queue.seal().flatMap(\.points))
    }

    /// The centre is outside the zone and the accuracy reaches into it.
    @Test func anUncertainPointIsDroppedFromPendingAndSealedBatchesAndOnAppend() async throws {
        let queue = try WatchBatchQueue(persistence: MemoryPersistence())
        let uncertain = [watchPoint(28), watchPoint(72)]
        #expect(uncertain.allSatisfy { !set.contains($0) && set.withholds($0) })
        try await queue.append([watchPoint(1), uncertain[0]])
        try await queue.seal()
        try await queue.append([uncertain[1], watchPoint(90)])
        try await queue.reconcile(zones: [zone])
        try await queue.append(uncertain)
        let points = try await queued(queue)
        #expect(points.map(\.timestamp) == [1, 90].map { watchPoint($0).timestamp })
        #expect(points.map(\.breakBefore) == [false, true])
    }

    /// A zone edit whose save stops at any write leaves nothing withheld to send, and the retry after a restart ends
    /// like an uninterrupted one. The writes are the main value, batch 1 and the removal of batch 2.
    @Test(arguments: 0..<3)
    func anInterruptedReconcileSendsNothingWithheldAndCanBeRetried(writes: Int) async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        for range in [0..<35, 40..<60] {
            try await queue.append(range.map { watchPoint($0) })
            try await queue.seal()
        }
        try await queue.append((65..<80).map { watchPoint($0) })

        persistence.failWrites(after: writes)
        await #expect(throws: ScriptedFailure.self) { try await queue.reconcile(zones: [zone]) }
        #expect(await queue.batchesToSend(outstanding: []).isEmpty)
        persistence.failWrites(after: nil)

        let reopened = try WatchBatchQueue(persistence: persistence)
        try await reopened.reconcile(zones: [zone])
        let points = try await queued(reopened)
        #expect(points.map(\.timestamp) == (Array(0..<27) + Array(74..<80)).map { watchPoint($0).timestamp })
        #expect(points.filter(\.breakBefore).map(\.timestamp) == [watchPoint(74).timestamp])
        #expect(persistence.storedBatchSeqs == [1, 3])
    }

    /// A seal after a reconcile that was not saved still leaves the withheld points out.
    @Test func aSealAfterAFailedReconcileLeavesWithheldPointsOut() async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        try await queue.append([watchPoint(1), watchPoint(28)])
        persistence.setFailSaves(true)
        await #expect(throws: ScriptedFailure.self) { try await queue.reconcile(zones: [zone]) }
        persistence.setFailSaves(false)

        #expect(try await queue.seal().flatMap(\.points).map(\.timestamp) == [watchPoint(1).timestamp])
        try await queue.append([watchPoint(90)])
        #expect(try await queue.seal().flatMap(\.points).map(\.breakBefore) == [true])
    }

    @Test func aCheckpointFilteredWithOlderZonesIsStoredWithoutItsPosition() async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        try await queue.reconcile(zones: [zone])
        let uncertain = watchPoint(28)
        try await queue.append([], filterState: ZoneFilterState(previousRaw: uncertain, held: uncertain))
        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(reopened.openedFilterState == ZoneFilterState(previousRaw: nil, previousRawInside: true))
    }

    /// The repeated fix never reaches the filter, so the replay itself has to drop the position it saved.
    @Test @MainActor func aRecorderWriteOfARepeatedFixDropsTheUncertainCheckpoint() async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        let uncertain = watchPoint(28)
        try await queue.append([], filterState: ZoneFilterState(previousRaw: uncertain, held: uncertain))

        let reopened = try WatchBatchQueue(persistence: persistence)
        let recorder = PointRecorder()
        recorder.add(.points([uncertain]))
        let written = try await recorder.write(to: reopened, orStored: ZoneFilterState(), zones: { [zone] })
        let owed = ZoneFilterState(previousRaw: nil, previousRawInside: true)
        #expect(written.state == owed)
        #expect(try WatchBatchQueue(persistence: persistence).openedFilterState == owed)
    }
}
