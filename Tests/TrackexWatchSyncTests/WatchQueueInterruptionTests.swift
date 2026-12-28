import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// An interruption between two writes, or a file under the wrong number, never costs a break, releases a fix twice or
/// repeats a sequence. Synthetic points only.
@Suite struct WatchQueueInterruptionTests {
    // MARK: Zone reconciliation

    /// About 20 m around the fixes of seconds 50 and 150: 32 to 68 and 132 to 168 lie inside.
    private let zones = [50, 150].map { ZoneCircle(centre: watchPoint($0).coordinate, radiusMetres: 20) }

    /// Batch 1 ends inside the first zone, 2 lies wholly in it and 3 starts in it; 4 ends inside the second one.
    /// What follows 4 carries the second break: a batch and pending points, or nothing yet.
    private func sealed(withSuccessor: Bool) async throws -> (queue: WatchBatchQueue, persistence: MemoryPersistence) {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        for range in [0..<40, 40..<60, 60..<75, 100..<140] + (withSuccessor ? [169..<175] : []) {
            try await queue.append(watchTrack(range))
            try await queue.seal()
        }
        if withSuccessor { try await queue.append(watchTrack(175..<178)) }
        return (queue, persistence)
    }

    /// Every batch the queue sends once one more point is recorded.
    private func sent(_ queue: WatchBatchQueue) async throws -> [Int: [Point]] {
        try await queue.append([watchPoint(200)])
        try await queue.seal()
        let batches = await queue.batchesToSend(outstanding: [])
        return Dictionary(uniqueKeysWithValues: batches.map { ($0.seq, $0.points) })
    }

    @Test(arguments: [true, false])
    func aReconcileInterruptedAtAnyWriteEndsLikeACleanOne(withSuccessor: Bool) async throws {
        let whole = try await sealed(withSuccessor: withSuccessor)
        let before = whole.persistence.mainWrites + whole.persistence.batchWrites
        try await whole.queue.reconcile(zones: zones)
        let writes = whole.persistence.mainWrites + whole.persistence.batchWrites - before
        let clean = try await sent(whole.queue)
        #expect(writes == 4, "batches 1, 3 and 4, and 5 or the main value")
        #expect(clean[3]?.first?.breakBefore == true)
        #expect(clean[5]?.first?.breakBefore == true)

        for stop in 0..<writes {
            let (queue, persistence) = try await sealed(withSuccessor: withSuccessor)
            persistence.failWrites(after: stop)
            await #expect(throws: ScriptedFailure.self) { try await queue.reconcile(zones: zones) }
            persistence.failWrites(after: nil)
            let reopened = try WatchBatchQueue(persistence: persistence)
            try await reopened.reconcile(zones: zones)
            #expect(try await sent(reopened) == clean, "stopped after \(stop) writes")
        }
    }

    // MARK: The filter checkpoint

    enum OldCheckpoint: CaseIterable { case withoutTime, absent }

    /// A main value whose checkpoint an older build wrote: without the time it took in, or none at all.
    private func age(_ persistence: MemoryPersistence, to old: OldCheckpoint) throws {
        let data = try #require(try persistence.load())
        var main = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var filter = try #require(main["filter"] as? [String: Any])
        filter["consumedThrough"] = nil
        main["filter"] = old == .absent ? nil : filter
        persistence.setMain(try JSONSerialization.data(withJSONObject: main))
    }

    /// The app ends after a stretch's end is saved with the points and before the tracker's own file is: the fix held
    /// until then is released once, and the next stretch starts with a break.
    @Test(arguments: OldCheckpoint.allCases)
    func aFinishAfterAnOldCheckpointReleasesTheHeldFixOnce(old: OldCheckpoint) async throws {
        let persistence = MemoryPersistence()
        let filter = ZoneFilter()
        var state = ZoneFilterState()
        _ = filter.filterLater([watchPoint(0)], zones: [], state: &state)
        try await WatchBatchQueue(persistence: persistence).append([], filterState: state)
        try age(persistence, to: old)
        let trackerCopy = state

        let queue = try WatchBatchQueue(persistence: persistence)
        state = await queue.filterState(orStored: trackerCopy)
        try await queue.append(filter.finishStretch(zones: [], state: &state), filterState: state)

        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(reopened.openedFilterState(orStored: trackerCopy).held == nil)
        var resumed = await reopened.filterState(orStored: trackerCopy)
        try await reopened.append(filter.filterLater([watchPoint(10)], zones: [], state: &resumed), filterState: resumed)
        try await reopened.append(filter.finishStretch(zones: [], state: &resumed), filterState: resumed)
        let points = try await reopened.seal().flatMap(\.points)
        #expect(points.map(\.timestamp) == [watchPoint(0), watchPoint(10)].map(\.timestamp))
        #expect(points.map(\.breakBefore) == [false, true])

        // A fix an older build held later than all of that still wins.
        let later = ZoneFilterState(previousRaw: watchPoint(20), held: watchPoint(20))
        #expect(try WatchBatchQueue(persistence: persistence).openedFilterState(orStored: later) == later)
    }

    /// The anchor of a removed zone leaves an old checkpoint, and with it the only time that checkpoint had.
    @Test func aReconcileThatDropsAnOldCheckpointsAnchorStaysNewerThanTheTrackersCopy() async throws {
        let persistence = MemoryPersistence()
        let anchored = ZoneFilterState(previousRaw: watchPoint(0), previousRawInside: true)
        try await WatchBatchQueue(persistence: persistence).append([], filterState: anchored)
        try age(persistence, to: .withoutTime)
        try await WatchBatchQueue(persistence: persistence).reconcile(zones: [])
        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(reopened.openedFilterState(orStored: anchored) == ZoneFilterState(previousRaw: nil, previousRawInside: true))
    }

    // MARK: A file that carries another batch's number

    @Test func aBatchUnderAnotherNumberIsSetAsideAndTheOthersGoOn() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-misnamed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let persistence = FileWatchSyncPersistence(url: folder.appendingPathComponent("sync.json"))
        let queue = try WatchBatchQueue(persistence: persistence)
        for second in 0..<4 {
            try await queue.append([watchPoint(second)])
            try await queue.seal()
        }
        let install = await queue.installID
        let stored = try persistence.loadBatches()
        let third = try #require(stored[3]), first = try #require(stored[1])
        // 2 holds a copy of 3, and one file lies above the last sequence.
        try persistence.saveBatch(third, seq: 2)
        try persistence.saveBatch(first, seq: 9)

        let opened = try WatchBatchQueue(persistence: persistence)
        #expect(opened.openingRepairs == [.batchSetAside(seq: 2), .batchSetAside(seq: 9)])
        #expect(await opened.unacknowledgedSeqs == [1, 3, 4])
        let kept = try FileManager.default.contentsOfDirectory(at: persistence.batchDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.hasPrefix("unreadable") }.map { try Data(contentsOf: $0) }
        #expect(Set(kept) == [third, first] && kept.count == 2)

        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(reopened.openingRepairs.isEmpty)
        #expect(await reopened.unacknowledgedSeqs == [1, 3, 4])
        try await reopened.append([watchPoint(10)])
        #expect(try await reopened.seal().map(\.seq) == [5])
        #expect(try await reopened.acknowledge(WatchAck(installID: install, ackedSeq: 1)) == 1)
        #expect(await reopened.floor == 2)
        let batches = await reopened.batchesToSend(outstanding: [])
        #expect(batches.map(\.seq) == [3, 4, 5])
        #expect(batches.flatMap(\.points).map(\.timestamp) == [2, 3, 10].map { watchPoint($0).timestamp })
        #expect(batches.flatMap(\.points).map(\.breakBefore) == [true, false, false])
        #expect(try await reopened.acknowledge(WatchAck(installID: install, ackedSeq: 5)) == 3)
        #expect(try WatchBatchQueue(persistence: persistence).openingRepairs.isEmpty)
    }
}

/// A damaged batch leaves a gap the phone can only learn of from the batch after it, which it may have already.
@Suite struct WatchRepairBreakDeliveryTests {
    enum Order: CaseIterable { case replayFirst, floorFirst, notHeld }

    @Test(arguments: Order.allCases)
    func theBreakOfADamagedBatchReachesTheStoredPoints(order: Order) async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        var batches: [WatchBatch] = []
        for second in [0, 10, 20] { batches.append(try await h.seal([watchPoint(second), watchPoint(second + 1)])) }
        try await h.transfer(batches[0])
        if order != .notHeld { try await h.transfer(batches[2]) }
        h.watchStorage.setBatch(Data([1]), seq: 2)
        try h.restartWatch()
        try await h.deliverLatestContext()
        let corrected = await h.watch.batchesToSend(outstanding: [])
        #expect(corrected.map(\.seq) == [3] && corrected[0].points[0].breakBefore)

        let context = await h.watch.context(state: .dormant)
        #expect(context.ackedSeq == 2)
        if order == .floorFirst { try await h.phone.receiver.applyFloor(context) }
        try await h.transfer(corrected[0])
        if order != .floorFirst { try await h.phone.receiver.applyFloor(context) }
        try await h.deliverLatestContext()

        #expect(await h.watch.unacknowledgedSeqs.isEmpty)
        let stored = try await h.pending().sorted { $0.timestamp < $1.timestamp }
        #expect(stored.map(\.timestamp) == [0, 1, 20, 21].map { watchPoint($0).timestamp })
        #expect(stored.map(\.breakBefore) == [false, false, true, false])
    }
}
