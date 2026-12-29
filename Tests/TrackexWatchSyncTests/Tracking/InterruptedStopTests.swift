import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// Stop is saved before the queued end of the stretch runs; a process that ends between the two leaves the filter
/// holding the stretch's last point, with no break owed. The next launch ends the stretch.
@Suite @MainActor struct InterruptedStopTests {
    private func recording(until seconds: TimeInterval) -> TrackerSnapshot {
        let end = watchPoint(0).timestamp.addingTimeInterval(seconds)
        var snapshot = TrackerSnapshot()
        _ = snapshot.policy.handle(.heartbeat, at: end.addingTimeInterval(-1000))
        _ = snapshot.policy.handle(.arm, at: end.addingTimeInterval(-1000))
        _ = snapshot.policy.handle(.moving, at: end.addingTimeInterval(-40))
        _ = snapshot.policy.handle(.presenceTimeout, at: end.addingTimeInterval(-10))
        return snapshot
    }

    private func reloaded(_ snapshot: TrackerSnapshot) throws -> TrackerSnapshot {
        try JSONDecoder().decode(TrackerSnapshot.self, from: JSONEncoder().encode(snapshot))
    }

    @Test func aStopCutOffBeforeItsFinishIsFinishedOnceAtTheNextLaunch() async throws {
        let storage = MemoryPersistence()
        let track = [0, 10, 20].map { watchPoint($0) }
        var snapshot = recording(until: 20)
        #expect(snapshot.policy.state == .full && !snapshot.hasUnfinishedStretch)
        let first = PointRecorder()
        first.add(.points(track))
        let written = try await first.write(
            to: WatchBatchQueue(persistence: storage), orStored: snapshot.filterState.state, zones: { [] })
        snapshot.filterState = StoredFilterState(written.state)
        #expect(!snapshot.hasUnfinishedStretch, "a running stretch has nothing to finish")
        // Stop is saved here; `.finish` was queued and the process ended before it ran.
        _ = snapshot.policy.handle(.stopPressed, at: track[2].timestamp)
        var next = try reloaded(snapshot)
        #expect(next.hasUnfinishedStretch)

        let queue = try WatchBatchQueue(persistence: storage)
        let recorder = PointRecorder()
        recorder.add(.finish)
        let finished = try await recorder.write(to: queue, orStored: next.filterState.state, zones: { [] })
        next.filterState = StoredFilterState(finished.state)
        #expect(try !reloaded(next).hasUnfinishedStretch, "once is enough, also after another launch")

        // Another stretch 30 s later, well inside the 120 s that make a gap on their own.
        recorder.add(.points([watchPoint(50), watchPoint(60)]))
        recorder.add(.finish)
        _ = try await recorder.write(to: queue, orStored: next.filterState.state, zones: { [] })
        let points = try await queue.seal().flatMap(\.points)
        #expect(points.map(\.timestamp) == [0, 10, 20, 50, 60].map { watchPoint($0).timestamp })
        #expect(points.dropFirst().map(\.breakBefore) == [false, false, true, false])
    }

    @Test func aFreshAndAFinishedStateOweNothing() {
        #expect(!TrackerSnapshot().hasUnfinishedStretch)
        var finished = TrackerSnapshot()
        finished.filterState = StoredFilterState(ZoneFilterState(previousRaw: nil, previousRawInside: true))
        #expect(!finished.hasUnfinishedStretch)
    }
}

/// What reaches the tracker while its stored state cannot be read.
@Suite struct DeferredTrackerInputTests {
    @Test func theNewestContextAndEveryControlWaitInOrderAndAreHandedOverOnce() {
        var deferred = DeferredTrackerInput()
        deferred.add(context: Data([1]), atLaunch: true)
        deferred.add(.press)
        deferred.add(.press)
        deferred.add(.stop)
        deferred.add(context: Data([2]), atLaunch: false)
        deferred.add(.reArmNotice(episodeID: "a"))
        let face = URL(string: "trackex://press?shown=needs-re-arm")!
        deferred.add(.complication(face))

        let waited = deferred.take()
        #expect(waited.context?.body == Data([2]) && waited.context?.atLaunch == false)
        #expect(waited.controls == [.press, .stop, .reArmNotice(episodeID: "a"), .complication(face)])
        #expect(deferred == DeferredTrackerInput())
        #expect(deferred.take().context == nil)
    }
}
