import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// Opening a queue that holds something wrong: a value that cannot be decoded, a batch too large to send, or a counter
/// that went back. No point that can still be read is lost, also when the app ends between two writes. Synthetic
/// points only.
@Suite struct WatchQueueRepairTests {
    private struct StoredBatch: Codable {
        var seq: Int
        var points: [Point]
    }

    /// Points whose numbers take full precision, about 300 bytes each when encoded.
    private func precisePoints(_ range: Range<Int>) -> [Point] {
        range.map { index in
            let step = Double(index)
            return Point(
                timestamp: Date(timeIntervalSince1970: 1_781_604_000.123 + step), utcOffsetMinutes: 60,
                latitude: 50 + step / 98_765.4321, longitude: 10 + step / 87_654.321, altitude: 180 + step / 7.7,
                horizontalAccuracy: 6 + step / 333.3, speed: 5 + step / 777.7, course: step / 1.7, source: .watch)
        }
    }

    private func times(_ points: [Point]) -> [Date] { points.map(\.timestamp).sorted() }

    // MARK: A batch too large to send

    /// Batch 1 holds 500 points, as a build without the size limit sealed them after a storage outage; 2 and 3 wait
    /// behind it.
    private func oversized() async throws -> MemoryPersistence {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        for second in [0, 600, 601] {
            try await queue.append([watchPoint(second)])
            try await queue.seal()
        }
        persistence.setBatch(try JSONEncoder().encode(StoredBatch(seq: 1, points: precisePoints(0..<500))), seq: 1)
        return persistence
    }

    @Test func aStoredBatchTooLargeToSendIsSplitWithoutRenumberingTheOthers() async throws {
        let persistence = try await oversized()
        let queue = try WatchBatchQueue(persistence: persistence)
        let batches = await queue.batchesToSend(outstanding: [])
        for batch in batches { #expect(try WatchPayloadCodec.encode(batch).count <= WatchBatchQueue.maxBodyBytes) }
        #expect(batches.map(\.seq) == Array(1...batches.count) && batches.count > 4)
        #expect(await queue.lastSeq == batches.count)
        #expect(queue.openingRepairs == [.batchSplit(seq: 1, parts: batches.count - 2)])
        // The phone may hold 2 and 3 already, so they stay what they were.
        #expect(batches[1].points == [watchPoint(600)] && batches[2].points == [watchPoint(601)])
        #expect(batches[0].points.first?.timestamp == precisePoints(0..<1)[0].timestamp)
        let split = batches.filter { ![2, 3].contains($0.seq) }.flatMap(\.points)
        #expect(split.map(\.timestamp) == precisePoints(0..<500).map(\.timestamp))

        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(await reopened.batchesToSend(outstanding: []) == batches)
        #expect(reopened.openingRepairs.isEmpty)
    }

    /// The app ends after any number of the split's writes: every point is still in a batch the queue sends.
    @Test(arguments: 0...5)
    func anInterruptedSplitLosesNoPoint(writesBeforeExit: Int) async throws {
        let persistence = try await oversized()
        persistence.failWrites(after: writesBeforeExit)
        _ = try? WatchBatchQueue(persistence: persistence)
        persistence.failWrites(after: nil)
        let queue = try WatchBatchQueue(persistence: persistence)
        let batches = await queue.batchesToSend(outstanding: [])
        for batch in batches { #expect(try WatchPayloadCodec.encode(batch).count <= WatchBatchQueue.maxBodyBytes) }
        let clean = try await WatchBatchQueue(persistence: oversized()).batchesToSend(outstanding: [])
        #expect(batches.map(\.seq) == clean.map(\.seq) && batches.map(\.points) == clean.map(\.points))
        #expect(await queue.lastSeq == clean.count)
    }

    /// The app ends three times when the new batches count already and the whole one is not yet shortened.
    @Test func aSplitStoppedBeforeItsLastWriteAgainAndAgainAddsNoCopies() async throws {
        let clean = try await WatchBatchQueue(persistence: oversized()).batchesToSend(outstanding: [])
        let persistence = try await oversized()
        persistence.failSaves(ofBatch: 1)
        for _ in 0..<3 {
            #expect(throws: ScriptedFailure.self) { _ = try WatchBatchQueue(persistence: persistence) }
            #expect(persistence.storedBatchSeqs == clean.map(\.seq))
        }
        persistence.failSaves(ofBatch: nil)
        let queue = try WatchBatchQueue(persistence: persistence)
        let batches = await queue.batchesToSend(outstanding: [])
        #expect(batches.map(\.seq) == clean.map(\.seq) && batches.map(\.points) == clean.map(\.points))
        #expect(await queue.unacknowledgedPointCount == 502)
        #expect(await queue.lastSeq == clean.count)
    }

    /// One of the new batches is damaged before the split resumes: the whole batch still has its points.
    @Test func aResumedSplitAddsOnlyThePointsNoOtherBatchHolds() async throws {
        let persistence = try await oversized()
        persistence.failSaves(ofBatch: 1)
        _ = try? WatchBatchQueue(persistence: persistence)
        persistence.failSaves(ofBatch: nil)
        persistence.setBatch(Data([1]), seq: 4)
        let queue = try WatchBatchQueue(persistence: persistence)
        let sent = await queue.batchesToSend(outstanding: []).flatMap(\.points)
        #expect(times(sent) == times(precisePoints(0..<500) + [watchPoint(600), watchPoint(601)]))
    }

    /// The phone already holds 2 and 3 behind the refused batch 1. It stores every point once and closes the sequence.
    @Test func thePhoneStoresEveryPointOfASplitBatchOnce() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        for second in [0, 600, 601] {
            let batch = try await h.seal([watchPoint(second)])
            if second > 0 { try await h.transfer(batch) }
        }
        h.watchStorage.setBatch(try JSONEncoder().encode(StoredBatch(seq: 1, points: precisePoints(0..<500))), seq: 1)
        try h.restartWatch()
        try await h.resendUnacknowledged()
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        let expected = precisePoints(0..<500) + [watchPoint(600), watchPoint(601)]
        #expect(try await h.pending().map(\.timestamp.epochMilliseconds).sorted()
            == expected.map(\.timestamp.epochMilliseconds).sorted())
    }

    // MARK: A value that cannot be decoded

    @Test func aDamagedBatchIsSetAsideAndTheOthersStillReachThePhone() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        for second in 0..<4 { _ = try await h.seal([watchPoint(second * 10)]) }
        h.watchStorage.setBatch(Data([1]), seq: 2)
        try h.restartWatch()
        #expect(h.watch.openingRepairs == [.batchSetAside(seq: 2)])
        #expect(h.watchStorage.setAsideCount == 1)
        #expect(await h.watch.unacknowledgedSeqs == [1, 3, 4])

        try await h.resendUnacknowledged()
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedSeqs == [3, 4], "the phone waits for 2")
        // The floor passes 2, so the phone stops waiting for it.
        let context = await h.watch.context(state: .dormant)
        #expect(context.ackedSeq == 2)
        try await h.phone.receiver.applyFloor(context)
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedSeqs.isEmpty)
        let stored = try await h.pending().sorted { $0.timestamp < $1.timestamp }
        #expect(stored.map(\.timestamp) == [0, 20, 30].map { watchPoint($0).timestamp })
        #expect(stored.map(\.breakBefore) == [false, true, false], "no line is drawn over the lost fixes")
    }

    @Test(arguments: 0...2)
    func anInterruptedSetAsideRunsAgain(writesBeforeExit: Int) async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        for second in 0..<2 {
            try await queue.append([watchPoint(second)])
            try await queue.seal()
        }
        persistence.setBatch(Data([1]), seq: 1)
        persistence.failWrites(after: writesBeforeExit)
        _ = try? WatchBatchQueue(persistence: persistence)
        persistence.failWrites(after: nil)
        let reopened = try WatchBatchQueue(persistence: persistence)
        let batches = await reopened.batchesToSend(outstanding: [])
        #expect(batches.map(\.seq) == [2])
        #expect(batches.first?.points.first?.breakBefore == true)
    }

    @Test(arguments: 0...2)
    func aDamagedMainValueKeepsTheBatchesUnderANewInstall(writesBeforeExit: Int) async throws {
        let persistence = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: persistence)
        for second in 0..<3 {
            try await queue.append([watchPoint(second)])
            try await queue.seal()
        }
        let install = await queue.installID
        try await queue.acknowledge(WatchAck(installID: install, ackedSeq: 1))
        persistence.setMain(Data([1]))
        // Interrupted after the damaged value was moved, the batches are found without one.
        persistence.failWrites(after: writesBeforeExit)
        _ = try? WatchBatchQueue(persistence: persistence)
        persistence.failWrites(after: nil)

        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(await reopened.installID != install)
        #expect(await reopened.lastSeq == 3)
        #expect(await reopened.floor == 1)
        #expect(await reopened.batchesToSend(outstanding: []).flatMap(\.points) == [watchPoint(1), watchPoint(2)])
        try await reopened.append([watchPoint(9)])
        #expect(try await reopened.seal().first?.points.first?.breakBefore == true)
    }

    @Test func damagedFilesAreKeptBesideTheQueue() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-repair-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let main = folder.appendingPathComponent("sync.json")
        let persistence = FileWatchSyncPersistence(url: main)
        let queue = try WatchBatchQueue(persistence: persistence)
        for second in 0..<2 {
            try await queue.append([watchPoint(second)])
            try await queue.seal()
        }
        try Data([1]).write(to: main)
        try Data([2]).write(to: persistence.batchDirectory.appendingPathComponent("1.json"))
        let reopened = try WatchBatchQueue(persistence: persistence)
        #expect(reopened.openingRepairs == [.mainSetAside, .batchSetAside(seq: 1)])
        #expect(await reopened.unacknowledgedSeqs == [2])
        func kept(in directory: URL) throws -> [Data] {
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension.hasPrefix("unreadable") }.map { try Data(contentsOf: $0) }
        }
        #expect(try kept(in: folder) == [Data([1])])
        #expect(try kept(in: persistence.batchDirectory) == [Data([2])])
        #expect(try WatchBatchQueue(persistence: persistence).openingRepairs.isEmpty)
    }

    // MARK: A counter that went back

    /// An older copy of the queue comes back after the phone committed five batches, and no high-water mark says so (a
    /// copy from an earlier build). The next points reuse numbers the phone has already seen; its acknowledgement must
    /// not delete them, and they must reach it.
    @Test func anAcknowledgementAboveTheCounterDeletesNothingAndStartsANewInstall() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        try await h.transfer(try await h.seal([watchPoint(0)]))
        try await h.deliverLatestContext()
        let olderCopy = try #require(try h.watchStorage.load())
        for second in 1..<5 {
            try await h.transfer(try await h.seal([watchPoint(second)]))
            try await h.deliverLatestContext()
        }
        let install = await h.watch.installID

        h.watchStorage.setMain(olderCopy)
        h.watchStorage.setHighWater(nil)
        try h.restartWatch()
        let reused = try await h.seal([watchPoint(100)])
        #expect(reused.seq == 2 && reused.installID == install)
        try await h.transfer(reused)
        try await h.deliverLatestContext()
        #expect(await h.watch.installID != install)
        #expect(await h.watch.unacknowledgedPointCount == 1, "the phone took it for a repeat")

        // What the watch app does after a context: it sends the batch again and publishes its context.
        try await h.resendUnacknowledged()
        try await h.phone.receiver.applyFloor(await h.watch.context(state: .dormant))
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(try await h.pending().contains { $0.timestamp == watchPoint(100).timestamp })
        // The new install survives a restart.
        let renewed = await h.watch.installID
        try h.restartWatch()
        #expect(await h.watch.installID == renewed)
    }
}

/// What the phone stores when a Watch goes on as a new install.
@Suite struct RenewedInstallTests {
    /// The restored copy still holds a sealed batch that the phone has stored since.
    @Test func aBatchSentAgainAfterARollbackIsStoredOnce() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        try await h.transfer(try await h.seal([watchPoint(0)]))
        try await h.deliverLatestContext()
        let waiting = try await h.seal([watchPoint(1)])
        let olderMain = try #require(try h.watchStorage.load())
        let olderBatch = try h.watchStorage.loadBatches()[waiting.seq]
        for batch in [waiting, try await h.seal([watchPoint(2)])] { try await h.transfer(batch) }
        try await h.deliverLatestContext()

        h.watchStorage.setMain(olderMain)
        h.watchStorage.setBatch(olderBatch, seq: waiting.seq)
        h.watchStorage.setHighWater(nil)
        try h.restartWatch()
        try await h.deliverLatestContext()
        #expect(await h.watch.installID != waiting.installID)
        try await h.resendUnacknowledged()
        try await h.phone.receiver.applyFloor(await h.watch.context(state: .dormant))
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(try await h.pending().map(\.timestamp) == (0..<3).map { watchPoint($0).timestamp })
    }

    /// The main value is damaged after the phone stored a batch and before the Watch learned of it.
    @Test func aBatchSentAgainAfterADamagedMainValueIsStoredOnce() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        try await h.transfer(try await h.seal([watchPoint(0), watchPoint(1)]))
        h.watchStorage.setMain(Data([1]))
        try h.restartWatch()
        try await h.resendUnacknowledged()
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(try await h.pending().map(\.timestamp) == [watchPoint(0), watchPoint(1)].map(\.timestamp))
    }

    /// Every batch was acknowledged, so only the main value says that points were waiting: they are lost with it.
    @Test func noLineIsDrawnOverThePointsLostWithTheMainValue() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        try await h.transfer(try await h.seal([watchPoint(0)]))
        try await h.deliverLatestContext()
        try await h.watch.append([watchPoint(10)])
        h.watchStorage.setMain(Data([1]))
        try h.restartWatch()
        try await h.transfer(try await h.seal([watchPoint(20)]))
        // The new install counts on from the old one, so the floor tells the phone where it starts.
        try await h.phone.receiver.applyFloor(await h.watch.context(state: .dormant))
        #expect(try await h.pending().map(\.breakBefore) == [false, true])
    }
}
