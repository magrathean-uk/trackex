import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

@Suite struct WatchBatchQueueTests {
    @Test func installIDAndSeqPersistInAFile() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-watchsync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let persistence = FileWatchSyncPersistence(url: directory.appendingPathComponent("sync.json"))
        let first = try WatchBatchQueue(persistence: persistence)
        let installID = await first.installID
        try await first.append((0..<501).map { watchPoint($0) })
        let sealed = try await first.seal()
        #expect(sealed.map(\.seq) == [1, 2, 3])
        #expect(sealed.map(\.points.count).reduce(0, +) == 501)

        let second = try WatchBatchQueue(persistence: persistence)
        #expect(await second.installID == installID)
        #expect(await second.lastSeq == 3)
        #expect(await second.batchesToSend(outstanding: [2]).map(\.seq) == [1, 3])
        try await second.append([watchPoint(2000)])
        #expect(try await second.seal().map(\.seq) == [4])
        #expect(try await second.acknowledge(WatchAck(installID: UUID(), ackedSeq: 4)) == 0)
        #expect(try await second.acknowledge(WatchAck(installID: installID, ackedSeq: 3)) == 3)
        #expect(await second.unacknowledgedSeqs == [4])
    }

    /// Points with full-precision fixes encode to about 300 bytes each, so the contract's 500 would not fit in one
    /// transfer: the batches are cut by size, in order and without a loss.
    @Test func aSealKeepsEveryBodyWithinTheTransferLimit() async throws {
        let points = (0..<500).map { index -> Point in
            let step = Double(index)
            return Point(
                timestamp: Date(timeIntervalSince1970: 1_781_604_000.123 + step), utcOffsetMinutes: 60,
                latitude: 50 + step / 98_765.4321, longitude: 10 + step / 87_654.321, altitude: 180 + step / 7.7,
                horizontalAccuracy: 6 + step / 333.3, speed: 5 + step / 777.7, course: step / 1.7, source: .watch)
        }
        let queue = try WatchBatchQueue(persistence: MemoryPersistence())
        try await queue.append(points)
        let sealed = try await queue.seal()
        #expect(sealed.count > 1)
        #expect(sealed.map(\.seq) == Array(1...sealed.count))
        #expect(sealed.flatMap(\.points) == points)
        for batch in sealed { #expect(try WatchPayloadCodec.encode(batch).count <= WatchBatchQueue.maxBodyBytes) }
        // Cut by size, not into needlessly small pieces.
        #expect(sealed.dropLast().allSatisfy { $0.points.count > 100 })
        #expect(await queue.pendingPointCount == 0)
    }

    /// The floor is derived: the lowest unacknowledged sequence minus 1, or `lastSeq` when none is left.
    @Test func theFloorFollowsTheAcknowledgements() async throws {
        let queue = try WatchBatchQueue(persistence: MemoryPersistence())
        let id = await queue.installID
        #expect(await queue.floor == 0)
        #expect(await queue.context(state: .idle) == WatchContext(installID: id, state: .idle, lastSeq: 0, ackedSeq: 0))
        for second in 0..<4 {
            try await queue.append([watchPoint(second)])
            try await queue.seal()
        }
        #expect(await queue.floor == 0)
        // An ack for another install, or nil, moves nothing.
        try await queue.acknowledge(WatchAck(installID: UUID(), ackedSeq: 4))
        try await queue.acknowledge(nil)
        #expect(await queue.floor == 0)
        try await queue.acknowledge(WatchAck(installID: id, ackedSeq: 2))
        #expect(await queue.floor == 2)
        // Pending points not yet sealed do not move the floor.
        try await queue.append([watchPoint(10)])
        #expect(await queue.floor == 2)
        try await queue.acknowledge(WatchAck(installID: id, ackedSeq: 4))
        #expect(await queue.unacknowledgedSeqs.isEmpty)
        #expect(await queue.floor == 4)
        #expect(await queue.context(state: .full).ackedSeq == 4)
        try await queue.seal()
        #expect(await queue.floor == 4)
        #expect(await queue.context(state: .full) == WatchContext(installID: id, state: .full, lastSeq: 5, ackedSeq: 4))
        // A stale lower ack changes nothing.
        try await queue.acknowledge(WatchAck(installID: id, ackedSeq: 1))
        #expect(await queue.floor == 4)
    }

    /// Issue 80: the second fix releases the first and becomes the held tail. The queue commits the released prefix
    /// with that filter state in one save; a restart before the tracker's own state file is written recovers the
    /// held fix from the queue and hands the prefix over once.
    @Test func aRestartBetweenTheQueueAndTrackerWritesKeepsTheHeldFix() async throws {
        let persistence = MemoryPersistence()
        let filter = ZoneFilter()
        let (a, b, c) = (watchPoint(0), watchPoint(10), watchPoint(20))
        let first = try WatchBatchQueue(persistence: persistence)
        var state = ZoneFilterState()
        #expect(filter.filterLater([a], zones: [], state: &state).isEmpty)
        try await first.append([], filterState: state)
        let trackerCheckpoint = state // the tracker's own state file holds A now
        let released = filter.filterLater([b], zones: [], state: &state)
        #expect(released.map(\.timestamp) == [a.timestamp] && state.held?.timestamp == b.timestamp)
        try await first.append(released, filterState: state)
        // The process ends here: the tracker's state file still holds the checkpoint from before B.

        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(reopened.openedFilterState?.held?.timestamp == b.timestamp)
        var resumed = await reopened.filterState(orStored: trackerCheckpoint)
        #expect(resumed.held?.timestamp == b.timestamp)
        try await reopened.append(filter.filterLater([c], zones: [], state: &resumed), filterState: resumed)
        try await reopened.append(filter.finish(zones: [], state: &resumed), filterState: resumed)
        let sealed = try await reopened.seal()
        #expect(sealed.flatMap(\.points).map(\.timestamp) == [a, b, c].map(\.timestamp))
        let reopenedID = await reopened.installID
        #expect(try await reopened.acknowledge(WatchAck(installID: reopenedID, ackedSeq: 1)) == 1)
        #expect(await reopened.unacknowledgedPointCount == 0)
    }

    /// Issue 80: a queue file from before the filter checkpoint moved into it still opens, keeps its points and
    /// batches, and leaves the tracker's own filter state in charge until the first combined write.
    @Test func aQueueFileWithoutAFilterCheckpointStillOpens() async throws {
        let persistence = MemoryPersistence()
        let installID = UUID()
        let old = try WatchBatchQueue(persistence: persistence, newInstallID: { installID })
        try await old.append([watchPoint(0)])
        try await old.seal()
        try await old.append([watchPoint(5)])
        let data = try #require(try persistence.load())
        #expect(String(bytes: data, encoding: .utf8)?.contains("\"filter\"") == false, "the file has the old layout")

        let upgraded = try WatchBatchQueue(persistence: persistence)
        #expect(upgraded.openedFilterState == nil)
        #expect(await upgraded.installID == installID)
        #expect(await upgraded.unacknowledgedSeqs == [1])
        #expect(await upgraded.pendingPointCount == 1)
        let stored = ZoneFilterState(previousRaw: watchPoint(5), previousRawInside: false, held: watchPoint(5))
        #expect(await upgraded.filterState(orStored: stored) == stored)
        try await upgraded.append([], filterState: ZoneFilterState(previousRaw: watchPoint(7), held: watchPoint(7)))
        #expect(try await upgraded.seal().map(\.seq) == [2])
        #expect(try await upgraded.acknowledge(WatchAck(installID: installID, ackedSeq: 2)) == 2)
        #expect(await upgraded.filterState(orStored: stored).held?.timestamp == watchPoint(7).timestamp)
    }

    /// Rollback blocker: with a drained queue whose checkpoint is empty, build 12 holds one outside fix in the
    /// tracker's own state and leaves the queue file untouched (it released nothing). After the re-upgrade that held
    /// fix is newer than the queue's checkpoint and must survive, at launch and at the next write.
    @Test func aHeldFixAnOlderBuildSavedAfterARollbackWinsOverAStaleCheckpoint() async throws {
        let persistence = MemoryPersistence()
        let filter = ZoneFilter()
        let queue = try WatchBatchQueue(persistence: persistence)
        var state = ZoneFilterState()
        try await queue.append(filter.filterLater([watchPoint(0), watchPoint(10)], zones: [], state: &state), filterState: state)
        try await queue.append(filter.finish(zones: [], state: &state), filterState: state)
        let installID = await queue.installID
        let sealed = try await queue.seal()
        #expect(try await queue.acknowledge(WatchAck(installID: installID, ackedSeq: sealed.last?.seq ?? 0)) == 1)
        #expect(await queue.unacknowledgedPointCount == 0 && state == ZoneFilterState())

        var build12 = state
        #expect(filter.filterLater([watchPoint(20)], zones: [], state: &build12).isEmpty)
        #expect(build12.held?.timestamp == watchPoint(20).timestamp)

        let upgraded = try WatchBatchQueue(persistence: persistence)
        #expect(upgraded.openedFilterState(orStored: build12) == build12) // new-api
        var resumed = await upgraded.filterState(orStored: build12)
        #expect(resumed.held?.timestamp == watchPoint(20).timestamp)
        try await upgraded.append(filter.filterLater([watchPoint(30)], zones: [], state: &resumed), filterState: resumed)
        try await upgraded.append(filter.finish(zones: [], state: &resumed), filterState: resumed)
        let handed = try await upgraded.seal().flatMap(\.points).map(\.timestamp)
        #expect(handed == [watchPoint(20), watchPoint(30)].map(\.timestamp))
    }

    /// The same check in a fresh install: the queue's checkpoint was empty from the start, so any held fix the
    /// tracker kept is newer.
    @Test func aNeverUsedCheckpointLeavesTheTrackersHeldFix() async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        try await queue.append([], filterState: ZoneFilterState())
        let held = ZoneFilterState(previousRaw: watchPoint(5), previousRawInside: false, held: watchPoint(5))
        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(await reopened.filterState(orStored: held) == held)
    }

    /// Issue 80 still holds after a finish: the queue's empty checkpoint (the held fix released into it) wins over
    /// the tracker's copy from a write before, so the fix is not handed over twice.
    @Test func aFinishWrittenOnlyToTheQueueIsNotUndoneByTheTrackersOlderCopy() async throws {
        let persistence = MemoryPersistence()
        let filter = ZoneFilter()
        let queue = try WatchBatchQueue(persistence: persistence)
        var state = ZoneFilterState()
        try await queue.append(filter.filterLater([watchPoint(0)], zones: [], state: &state), filterState: state)
        let trackerCopy = state
        try await queue.append(filter.finish(zones: [], state: &state), filterState: state)

        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(reopened.openedFilterState(orStored: trackerCopy) == ZoneFilterState()) // new-api
        var resumed = await reopened.filterState(orStored: trackerCopy)
        #expect(resumed == ZoneFilterState())
        try await reopened.append(filter.finish(zones: [], state: &resumed), filterState: resumed)
        #expect(try await reopened.seal().flatMap(\.points).map(\.timestamp) == [watchPoint(0).timestamp])
    }

    @Test func failedSaveChangesNothing() async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        try await queue.append([watchPoint(0)])
        persistence.setFailSaves(true)
        await #expect(throws: ScriptedFailure.self) { try await queue.seal() }
        await #expect(throws: ScriptedFailure.self) { try await queue.append([watchPoint(10)]) }
        #expect(await queue.lastSeq == 0)
        #expect(await queue.pendingPointCount == 1)
        persistence.setFailSaves(false)
        #expect(try await queue.seal().map(\.seq) == [1])
        var phone = watchPoint(20)
        phone.source = .phone
        await #expect(throws: WatchBatchQueueError.notAWatchPoint) { try await queue.append([phone]) }
    }
}
