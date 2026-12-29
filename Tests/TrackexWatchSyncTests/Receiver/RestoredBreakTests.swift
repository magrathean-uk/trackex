import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexWatchSync

/// An older main value of the Watch comes back holding a fix the phone has stored since: the line must not be joined
/// to the next fix over the one that was lost. Synthetic points and zones only.
@Suite struct RestoredBreakTests {
    /// Why fix 20 is not in the queue: it was too coarse to keep, or it was clear and the tracker's copy did not
    /// survive with it.
    enum Lost: CaseIterable { case uncertain, clear }

    private let zone = ZoneCircle(centre: watchPoint(0, lat: 50.01).coordinate, radiusMetres: 50)

    /// The steps of `PointRecorder.write`: nothing is taken over when the save fails.
    private func record(_ fix: Point, _ h: ReceiverHarness, _ tracker: inout ZoneFilterState) async throws {
        var state = await h.watch.filterState(orStored: tracker)
        let released = ZoneFilter().filterLater([fix], zones: [zone], state: &state)
        try await h.watch.append(released, filterState: state)
        tracker = state
    }

    private func afterThreeAcknowledgements(witnessed: Bool) async throws -> ReceiverHarness {
        let h = try await ReceiverHarness(zones: [zone], witnessed: witnessed)
        try await h.launchPhone()
        for second in 0..<3 {
            try await h.transfer(try await h.seal([watchPoint(second)]))
            try await h.deliverLatestContext()
        }
        return h
    }

    @Test(arguments: Lost.allCases, [false, true])
    func thePhoneBreaksTheLineBeforeTheNextFix(lost: Lost, witnessed: Bool) async throws {
        let h = try await afterThreeAcknowledgements(witnessed: witnessed)
        var tracker = ZoneFilterState()
        try await record(watchPoint(10), h, &tracker)
        let older = try #require(try h.watchStorage.load())
        let stale = tracker

        var fix = watchPoint(20)
        if lost == .uncertain { fix.horizontalAccuracy = 3000 }
        try await record(fix, h, &tracker)
        let fourth = try await h.watch.seal()
        try await h.transfer(try #require(fourth.first))
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        if lost == .clear { tracker = stale }

        h.watchStorage.setMain(older)
        h.watchStorage.failWrites(after: 0)
        #expect(throws: ScriptedFailure.self) { try h.restartWatch() }
        h.watchStorage.failWrites(after: nil)
        try h.restartWatch()
        tracker = h.watch.openedFilterState(orStored: tracker).withoutInterior(zones: [zone])

        // The first write of fix 30 and the first seal fail; both are tried again, with a restart between.
        h.watchStorage.setFailSaves(true)
        do {
            try await record(watchPoint(30), h, &tracker)
            Issue.record("the save should fail")
        } catch is ScriptedFailure {}
        h.watchStorage.setFailSaves(false)
        try await record(watchPoint(30), h, &tracker)
        var state = await h.watch.filterState(orStored: tracker)
        let released = ZoneFilter().finishStretch(zones: [zone], state: &state)
        try await h.watch.append(released, filterState: state)
        h.watchStorage.failWrites(after: 0)
        do {
            _ = try await h.watch.seal()
            Issue.record("the seal should fail")
        } catch is ScriptedFailure {}
        h.watchStorage.failWrites(after: nil)
        try h.restartWatch()
        let batches = try await h.watch.seal()
        #expect(batches.map(\.seq) == [5])
        let next = try #require(batches.first?.points.last)
        #expect(next.timestamp == watchPoint(30).timestamp && next.breakBefore)

        try await h.resendUnacknowledged()
        try await h.resendUnacknowledged()
        try await h.deliverLatestContext()
        #expect(await h.watch.unacknowledgedPointCount == 0)
        let stored = try await h.pending().filter { !$0.synthetic }.sorted { $0.timestamp < $1.timestamp }
        #expect(stored.map(\.timestamp) == [0, 1, 2, 10, 30].map { watchPoint($0).timestamp })
        #expect(stored.map(\.breakBefore) == [false, false, false, false, true])
    }
}
