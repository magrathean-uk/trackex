import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexWatchSync

/// #88: an older copy of the Watch's main value comes back, and its counter would catch up with numbers the phone has
/// committed. Synthetic points only.
@Suite struct ReusedNumberTests {
    enum Ack: CaseIterable { case beforeTheTransfer, afterTheTransfer }

    /// The phone has committed `through` batches of one point each. The Watch's main value from just after the first
    /// acknowledgement comes back, and the Watch restarts.
    private func rolledBack(through: Int) async throws -> (h: ReceiverHarness, install: UUID) {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        try await h.transfer(try await h.seal([watchPoint(0)]))
        try await h.deliverLatestContext()
        let olderCopy = try #require(try h.watchStorage.load())
        for second in 1..<through {
            try await h.transfer(try await h.seal([watchPoint(second)]))
            try await h.deliverLatestContext()
        }
        let install = await h.watch.installID
        h.watchStorage.setMain(olderCopy)
        try h.restartWatch()
        return (h, install)
    }

    private func stored(_ h: ReceiverHarness) async throws -> [Int64] {
        try await h.pending().filter { !$0.synthetic }.map(\.timestamp.epochMilliseconds).sorted()
    }

    private func milliseconds(_ seconds: [Int]) -> [Int64] { seconds.map { watchPoint($0).timestamp.epochMilliseconds } }

    /// Without the high-water mark, 2 against 2 deletes the only new batch, 2 against 3 deletes the first of the two,
    /// and an early acknowledgement does the same before anything was sent.
    @Test(arguments: [(through: 2, new: 1), (through: 2, new: 2), (through: 5, new: 1)], Ack.allCases)
    func everyNewPointSurvivesExactlyOnce(history: (through: Int, new: Int), ack: Ack) async throws {
        let (h, install) = try await rolledBack(through: history.through)
        let new = (0..<history.new).map { 100 + $0 * 10 }
        var batches: [WatchBatch] = []
        for second in new { batches.append(try await h.seal([watchPoint(second)])) }
        #expect(batches.map(\.seq) == Array((history.through + 1)...(history.through + history.new)))
        #expect(batches.allSatisfy { $0.installID == install })

        if ack == .beforeTheTransfer {
            try await h.deliverLatestContext()
            #expect(await h.watch.unacknowledgedPointCount == history.new, "the old acknowledgement covers none")
        }
        // Late arrivals: the last batch first.
        for batch in batches.reversed() { try await h.transfer(batch) }
        // The reply is lost, the Watch restarts twice and sends again.
        try h.restartWatch()
        try h.restartWatch()
        try await h.resendUnacknowledged()
        try await h.deliverLatestContext()

        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(await h.watch.installID == install, "no new install is needed")
        #expect(try await stored(h) == milliseconds(Array(0..<history.through) + new))
    }

    /// Only the main value goes back: the newer batch still waiting beside it lies above the old counter.
    @Test func aWaitingBatchAboveTheOldCounterIsStillSent() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        try await h.transfer(try await h.seal([watchPoint(0)]))
        try await h.deliverLatestContext()
        let olderCopy = try #require(try h.watchStorage.load())
        _ = try await h.seal([watchPoint(10)])
        h.watchStorage.setMain(olderCopy)
        try h.restartWatch()
        #expect(await h.watch.unacknowledgedSeqs == [2])

        let next = try await h.seal([watchPoint(20)])
        #expect(next.seq == 3 && next.points[0].breakBefore, "what the old copy did not hold may be lost")
        try await h.resendUnacknowledged()
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(try await stored(h) == milliseconds([0, 10, 20]))
    }

    /// The raised counter is saved in one write; each write of the next seal may be the last before an exit.
    @Test(arguments: 0...3)
    func anInterruptionAtAnyWriteLosesNothing(writesBeforeExit: Int) async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        try await h.transfer(try await h.seal([watchPoint(0)]))
        try await h.deliverLatestContext()
        let olderCopy = try #require(try h.watchStorage.load())
        try await h.transfer(try await h.seal([watchPoint(1)]))
        try await h.deliverLatestContext()
        h.watchStorage.setMain(olderCopy)

        // Opening after the rollback writes the raised counter. The seal below then writes the batch, the main value
        // and the mark.
        h.watchStorage.failWrites(after: 0)
        #expect(throws: ScriptedFailure.self) { try h.restartWatch() }
        h.watchStorage.failWrites(after: nil)
        try h.restartWatch()
        try await h.watch.append([watchPoint(100)])
        h.watchStorage.failWrites(after: writesBeforeExit)
        let returned = try? await h.watch.seal()
        #expect((returned == nil) == (writesBeforeExit < 3), "nothing is returned before the mark is saved")
        h.watchStorage.failWrites(after: nil)
        try h.restartWatch()
        try await h.watch.seal()
        try await h.resendUnacknowledged()
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(try await stored(h) == milliseconds([0, 1, 100]))

        // The mark kept up: the same old copy coming back again still reuses no number.
        h.watchStorage.setMain(olderCopy)
        try h.restartWatch()
        try await h.transfer(try await h.seal([watchPoint(200)]))
        #expect(try await stored(h) == milliseconds([0, 1, 100, 200]))
    }

    /// The floor still tells a phone that lost its store where the sequence stands.
    @Test func theFloorClosesTheGapForAResetPhoneAfterARollback() async throws {
        let (h, _) = try await rolledBack(through: 3)
        try h.resetPhone()
        try await h.launchPhone()
        try await h.transfer(try await h.seal([watchPoint(100)]))
        try await h.phone.receiver.applyFloor(await h.watch.context(state: .dormant))
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(try await stored(h) == milliseconds([100]))
    }

    /// Points the user deleted stay deleted when the old copy sends its batch again.
    @Test func aDeletedDayStaysDeletedAfterARollback() async throws {
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        let first = try await h.seal([watchPoint(0)])
        let olderMain = try #require(try h.watchStorage.load())
        let olderBatch = try h.watchStorage.loadBatches()[first.seq]
        try await h.transfer(first)
        try await h.deliverLatestContext()
        _ = try await h.phone.store.deleteLocally(.day(watchPoint(0).day))
        h.watchStorage.setMain(olderMain)
        h.watchStorage.setBatch(olderBatch, seq: first.seq)
        try h.restartWatch()

        var later = watchPoint(500)
        later.timestamp = Date(epochMilliseconds: Date().addingTimeInterval(60).epochMilliseconds)
        _ = try await h.seal([later])
        try await h.resendUnacknowledged()
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(try await stored(h) == [later.timestamp.epochMilliseconds])
    }

    @Test func zoneFilteringStillAppliesAfterARollback() async throws {
        let (h, _) = try await rolledBack(through: 2)
        try await h.watch.reconcile(zones: [ZoneCircle(centre: watchPoint(100).coordinate, radiusMetres: 20)])
        try await h.transfer(try await h.seal([watchPoint(100), watchPoint(200)]))
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(try await stored(h) == milliseconds([0, 1, 200]))
    }
}
