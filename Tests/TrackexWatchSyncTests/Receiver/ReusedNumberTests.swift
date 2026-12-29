import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexWatchSync

/// #88: an older copy of the Watch's main value comes back, and its counter would catch up with numbers the phone has
/// committed. Each case runs without a witness and with one, as on the Watch. Synthetic points only.
@Suite struct ReusedNumberTests {
    enum Ack: CaseIterable { case beforeTheTransfer, afterTheTransfer }

    struct History {
        var through: Int
        var new: Int
        var witnessed: Bool

        static let all = [false, true].flatMap { witnessed in
            [(2, 1), (2, 2), (5, 1)].map { History(through: $0.0, new: $0.1, witnessed: witnessed) }
        }
    }

    /// What comes back before the interrupted seal. `nothing` is the control: an ordinary restart.
    enum Restore { case nothing, mainValue, folder }

    struct Scenario {
        var restore: Restore
        var witnessed: Bool

        /// Without a witness a restored folder takes the mark back with it, so that pair is not listed.
        static let all = [
            Scenario(restore: .nothing, witnessed: false), Scenario(restore: .nothing, witnessed: true),
            Scenario(restore: .mainValue, witnessed: false), Scenario(restore: .mainValue, witnessed: true),
            Scenario(restore: .folder, witnessed: true)
        ]
    }

    /// The phone has committed `through` batches of one point each. The Watch's main value from just after the first
    /// acknowledgement comes back, and the Watch restarts.
    private func rolledBack(through: Int, witnessed: Bool) async throws -> (h: ReceiverHarness, install: UUID) {
        let h = try await ReceiverHarness(witnessed: witnessed)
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
    @Test(arguments: History.all, Ack.allCases)
    func everyNewPointSurvivesExactlyOnce(history: History, ack: Ack) async throws {
        let (h, install) = try await rolledBack(through: history.through, witnessed: history.witnessed)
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
    @Test(arguments: [false, true])
    func aWaitingBatchAboveTheOldCounterIsStillSent(witnessed: Bool) async throws {
        let h = try await ReceiverHarness(witnessed: witnessed)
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

    /// The phone holds 1 and 2 and its latest context acknowledges 2. A seal writes the batch, the main value, the
    /// mark and, with a witness, the witness. The process may exit before any of them.
    @Test(arguments: Scenario.all, 0...4)
    func anInterruptionAtAnyWriteLosesNothing(scenario: Scenario, writesBeforeExit: Int) async throws {
        let h = try await ReceiverHarness(witnessed: scenario.witnessed)
        try await h.launchPhone()
        try await h.transfer(try await h.seal([watchPoint(0)]))
        try await h.deliverLatestContext()
        let olderMain = try #require(try h.watchStorage.load())
        let olderFolder = h.watchStorage.copyFolder()
        try await h.transfer(try await h.seal([watchPoint(1)]))
        try await h.deliverLatestContext()
        let install = await h.watch.installID
        let comeBack: () -> Void = {
            switch scenario.restore {
            case .nothing: break
            case .mainValue: h.watchStorage.setMain(olderMain)
            case .folder: h.watchStorage.restore(olderFolder)
            }
        }

        comeBack()
        if scenario.restore != .nothing {
            // Opening after a rollback writes the raised counter before anything else.
            h.watchStorage.failWrites(after: 0)
            #expect(throws: ScriptedFailure.self) { try h.restartWatch() }
            h.watchStorage.failWrites(after: nil)
        }
        try h.restartWatch()
        try await interruptedSeal(h, witnessed: scenario.witnessed, writesBeforeExit: writesBeforeExit)
        try await theOldAcknowledgementDeletesNothingNew(h, sealKept: writesBeforeExit >= 2)
        #expect(await h.watch.installID == install)

        // The mark and the witness kept up: the same old copy coming back again reuses no number.
        comeBack()
        try h.restartWatch()
        let next = try await h.seal([watchPoint(200)])
        #expect(next.seq == 4 && next.installID == install)
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedSeqs == [4], "the acknowledgement of 3 deletes nothing new")
        try await h.resendUnacknowledged()
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(try await stored(h) == milliseconds([0, 1, 100, 200]))
    }

    /// Seals point 100, stops after `writesBeforeExit` writes and restarts.
    private func interruptedSeal(_ h: ReceiverHarness, witnessed: Bool, writesBeforeExit: Int) async throws {
        try await h.watch.append([watchPoint(100)])
        h.watchStorage.failWrites(after: writesBeforeExit)
        let returned = try? await h.watch.seal()
        #expect((returned == nil) == (writesBeforeExit < (witnessed ? 4 : 3)), "nothing is returned before every write")
        h.watchStorage.failWrites(after: nil)
        try h.restartWatch()
    }

    /// The seal counts once the main value is saved, its second write; before that the point is still pending.
    private func theOldAcknowledgementDeletesNothingNew(_ h: ReceiverHarness, sealKept: Bool) async throws {
        #expect(await h.watch.lastSeq == (sealKept ? 3 : 2))
        #expect(await h.watch.unacknowledgedSeqs == (sealKept ? [3] : []))
        #expect(await h.watch.pendingPointCount == (sealKept ? 0 : 1))
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedSeqs == (sealKept ? [3] : []))
        #expect(await h.watch.unacknowledgedPointCount == 1)

        try await h.watch.seal()
        #expect(await h.watch.unacknowledgedSeqs == [3])
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedSeqs == [3], "still the acknowledgement of 2")
        try await h.resendUnacknowledged()
        #expect(try await stored(h) == milliseconds([0, 1, 100]))
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0, "the acknowledgement of 3 deletes it")
    }

    /// The floor still tells a phone that lost its store where the sequence stands.
    @Test(arguments: [false, true])
    func theFloorClosesTheGapForAResetPhoneAfterARollback(witnessed: Bool) async throws {
        let (h, _) = try await rolledBack(through: 3, witnessed: witnessed)
        try h.resetPhone()
        try await h.launchPhone()
        try await h.transfer(try await h.seal([watchPoint(100)]))
        try await h.phone.receiver.applyFloor(await h.watch.context(state: .dormant))
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(try await stored(h) == milliseconds([100]))
    }

    /// Points the user deleted stay deleted when the old copy sends its batch again.
    @Test(arguments: [false, true])
    func aDeletedDayStaysDeletedAfterARollback(witnessed: Bool) async throws {
        let h = try await ReceiverHarness(witnessed: witnessed)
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

    @Test(arguments: [false, true])
    func zoneFilteringStillAppliesAfterARollback(witnessed: Bool) async throws {
        let (h, _) = try await rolledBack(through: 2, witnessed: witnessed)
        try await h.watch.reconcile(zones: [ZoneCircle(centre: watchPoint(100).coordinate, radiusMetres: 20)])
        try await h.transfer(try await h.seal([watchPoint(100), watchPoint(200)]))
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        #expect(try await stored(h) == milliseconds([0, 1, 200]))
    }
}
