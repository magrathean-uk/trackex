import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// #88: a write fails and the app goes on without restarting. What the next operation saves must not undo what is
/// already on disk. Synthetic points only.
@Suite struct WatchQueueFailedSealTests {
    enum Appending: CaseIterable { case points, pointsAndCheckpoint }

    struct Stop {
        var witnessed: Bool
        /// Writes of the seal that go through: batch, main value, mark and, with a witness, the witness.
        var writes: Int

        static let all = [false, true].flatMap { witnessed in
            (0..<(witnessed ? 4 : 3)).map { Stop(witnessed: witnessed, writes: $0) }
        }
    }

    /// Point 0 is in batch 1, point 10 waits, and the seal of point 10 fails.
    private func failedSeal(_ stop: Stop) async throws -> (queue: WatchBatchQueue, persistence: MemoryPersistence) {
        let persistence = MemoryPersistence(witnessed: stop.witnessed)
        let queue = try WatchBatchQueue(persistence: persistence)
        try await queue.append([watchPoint(0)])
        try await queue.seal()
        try await queue.append([watchPoint(10)])
        persistence.failWrites(after: stop.writes)
        await #expect(throws: ScriptedFailure.self) { try await queue.seal() }
        persistence.failWrites(after: nil)
        return (queue, persistence)
    }

    private func append(_ second: Int, to queue: WatchBatchQueue, _ appending: Appending) async throws {
        switch appending {
        case .points: try await queue.append([watchPoint(second)])
        case .pointsAndCheckpoint:
            try await queue.append([watchPoint(second)], filterState: ZoneFilterState(previousRaw: watchPoint(second)))
        }
    }

    /// Every point once, in order, without a break, under consecutive numbers.
    private func expectOnce(_ queue: WatchBatchQueue, _ seconds: [Int]) async throws {
        try await queue.seal()
        let batches = await queue.batchesToSend(outstanding: [])
        let points = batches.flatMap(\.points)
        #expect(points.map(\.timestamp) == seconds.map { watchPoint($0).timestamp })
        #expect(points.allSatisfy { !$0.breakBefore })
        #expect(batches.map(\.seq) == Array(1...batches.count))
    }

    /// With the witness as the failing write the mark is saved already. An append that wrote the old counter back
    /// made the restart take this for a rollback: batch 2 was kept and point 10 sealed again, after a break.
    @Test(arguments: Stop.all, Appending.allCases)
    func anAppendAndARestartAfterAFailedSealKeepEveryPointOnce(stop: Stop, appending: Appending) async throws {
        let (queue, persistence) = try await failedSeal(stop)
        let main = persistence.mainWrites, batch = persistence.batchWrites
        let mark = persistence.highWaterWrites, witness = persistence.witnessWrites
        try await append(20, to: queue, appending)
        #expect(persistence.mainWrites == main + 1, "an append is one write")
        #expect(persistence.batchWrites == batch && persistence.highWaterWrites == mark && persistence.witnessWrites == witness)

        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(reopened.openingRepairs.isEmpty)
        try await expectOnce(reopened, [0, 10, 20])
        let lastSeq = await reopened.lastSeq
        #expect(try persistence.loadHighWater() == lastSeq)
        if stop.witnessed { #expect(try persistence.loadWitness()?.lastSeq == lastSeq) }
    }

    /// The same without a restart between: the retry writes what is owed before anything is sent.
    @Test(arguments: Stop.all, Appending.allCases)
    func aRetryAfterAFailedSealWritesWhatIsOwed(stop: Stop, appending: Appending) async throws {
        let (queue, persistence) = try await failedSeal(stop)
        try await append(20, to: queue, appending)
        try await expectOnce(queue, [0, 10, 20])
        #expect(try persistence.loadHighWater() == 3 - (stop.writes < 2 ? 1 : 0))
        if stop.witnessed { #expect(try persistence.loadWitness()?.lastSeq == persistence.loadHighWater()) }
        try await expectOnce(try WatchBatchQueue(persistence: persistence), [0, 10, 20])
    }

    /// A mark that goes on failing holds back every send, and no append waits for it.
    @Test(arguments: [false, true])
    func nothingIsSentWhileTheMarkCannotBeSaved(witnessed: Bool) async throws {
        let persistence = MemoryPersistence(witnessed: witnessed)
        let queue = try WatchBatchQueue(persistence: persistence)
        try await queue.append([watchPoint(0)])
        persistence.failHighWaterSaves(true)
        await #expect(throws: ScriptedFailure.self) { try await queue.seal() }
        #expect(await queue.batchesToSend(outstanding: []).isEmpty)
        await #expect(throws: ScriptedFailure.self) { try await queue.seal() }
        await #expect(throws: ScriptedFailure.self) { try await queue.reconcile(zones: []) }
        try await queue.append([watchPoint(10)])
        await #expect(throws: ScriptedFailure.self) { try await queue.seal() }
        #expect(await queue.batchesToSend(outstanding: []).isEmpty)
        persistence.failHighWaterSaves(false)

        #expect(await queue.batchesToSend(outstanding: []).map(\.seq) == [1, 2])
        #expect(try persistence.loadHighWater() == 2)
        if witnessed { #expect(try persistence.loadWitness()?.lastSeq == 2) }
        try await expectOnce(queue, [0, 10])
    }

    /// The phone's view of the failing witness write: each point stored once and no line broken.
    @Test func thePhoneStoresEveryPointOnceAfterAFailedWitnessWrite() async throws {
        let h = try await ReceiverHarness(witnessed: true)
        try await h.launchPhone()
        _ = try await h.seal([watchPoint(0)])
        try await h.watch.append([watchPoint(10)])
        h.watchStorage.failWrites(after: 3)
        await #expect(throws: ScriptedFailure.self) { try await h.watch.seal() }
        h.watchStorage.failWrites(after: nil)
        try await h.watch.append([watchPoint(20)])
        try h.restartWatch()
        try await h.watch.seal()
        try await h.resendUnacknowledged()
        try await h.deliverLatestContext()

        #expect(await h.watch.unacknowledgedPointCount == 0)
        let stored = try await h.pending().sorted { $0.timestamp < $1.timestamp }
        #expect(stored.map(\.timestamp) == [0, 10, 20].map { watchPoint($0).timestamp })
        #expect(stored.allSatisfy { !$0.breakBefore })
    }

    /// Batch 1 ends inside one zone and batch 2 inside another. The main value and batch 2 are saved and batch 1 is
    /// not: only the main value still says that a break is owed after batch 2, and an append must not lose it.
    @Test(arguments: [false, true])
    func anAppendAfterAFailedReconcileKeepsTheOwedBreak(restarts: Bool) async throws {
        let zones = [50, 150].map { ZoneCircle(centre: watchPoint($0).coordinate, radiusMetres: 20) }
        let persistence = MemoryPersistence()
        var queue = try WatchBatchQueue(persistence: persistence)
        for range in [20..<40, 100..<140] {
            try await queue.append(watchTrack(range))
            try await queue.seal()
        }
        persistence.failWrites(after: 2)
        await #expect(throws: ScriptedFailure.self) { try await queue.reconcile(zones: zones) }
        persistence.failWrites(after: nil)
        try await queue.append([watchPoint(200)])

        if restarts { queue = try WatchBatchQueue(persistence: persistence) }
        try await queue.reconcile(zones: zones)
        try await queue.seal()
        let points = await queue.batchesToSend(outstanding: []).flatMap(\.points)
        let set = ZoneSet(circles: zones)
        #expect(points.allSatisfy { !set.withholds($0) })
        let kept = (watchTrack(20..<40) + watchTrack(100..<140)).filter { !set.withholds($0) }
        #expect(points.map(\.timestamp) == (kept + [watchPoint(200)]).map(\.timestamp))
        #expect(points.last?.breakBefore == true)
    }
}
