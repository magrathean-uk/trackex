import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHistory

/// Keys an import undo removed are dropped from day detail, cached or fresh, like day and area tombstones
/// (DEC-060). Synthetic coordinates only.
@Suite struct ImportUndoHistoryTests {
    /// A gpx import of day 2: the walk's positions 15 s later, as a second source.
    private func gpxWalk() -> [Point] {
        walk(on: day2).map { p in
            var p = p
            p.source = .gpx
            p.timestamp = p.timestamp.addingTimeInterval(15)
            return p
        }
    }

    /// Imports `points` as one gpx run on the phone, then undoes it; returns the run id.
    private func importAndUndo(_ rig: Rig, _ points: [Point]) async throws -> Int64 {
        rig.clock.set(noon(day2) + 3_600)
        let receipt = try await rig.store.pointSink.importing(.gpx, title: "walk.gpx")
            .commit(points, origin: .gpx(routeID: "walk#0"), endOfStream: true)
        #expect(receipt.stored == points.count)
        let run = try #require(try await rig.store.importRuns().first)
        try await rig.store.undoImport(run.id)
        return run.id
    }

    @Test func undonePointsAreGoneFromACachedDayWhileOfflineAndAfterARelaunch() async throws {
        let rig = try Rig()
        let gpx = gpxWalk()
        await rig.hub.setDay(day2, [.init(nil, walk(on: day2) + gpx, nil, "p-1")])
        let before = try await rig.history.day(day2)
        #expect(before.value.points.filter { $0.source == .gpx }.count == gpx.count)

        await rig.hub.setFailure(.unreachable)
        _ = try await importAndUndo(rig, gpx)

        for history in [rig.history, rig.relaunched()] {
            let after = try await history.day(day2)
            #expect(after.origin == .cache)
            #expect(after.value.points.allSatisfy { $0.source == .phone })
            #expect(after.value.points.count == walk(on: day2).count)
        }
    }

    @Test func aReplyStillHoldingUndoneKeysIsScrubbedUntilTheHubConfirmsAndThenShowsWhatItKept() async throws {
        let rig = try Rig()
        let gpx = gpxWalk()
        await rig.hub.setDay(day2, [.init(nil, gpx, nil, "p-1")])
        _ = try await importAndUndo(rig, gpx)

        // The undo has not reached the hub: its reply still holds the points, which are hidden.
        #expect(try await rig.history.day(day2).value.points.isEmpty)

        // The hub confirmed the undo but kept every key for an earlier import: a reply requested after the
        // confirmation shows them.
        let operation = try #require(try await rig.store.operations().first)
        try await rig.store.markInFlight(operation.id)
        try await rig.store.acknowledgeDelete(operation.id, hubDeleted: 0, hubKept: gpx.count)
        rig.clock.advance(60)
        await rig.hub.setDay(day2, [.init(nil, gpx, nil, "p-2")])
        let fresh = try await rig.history.day(day2)
        #expect(fresh.origin == .hub)
        #expect(fresh.value.points.count == gpx.count)
        #expect(try await rig.store.importRuns().first?.hubKept == gpx.count)
    }
}
