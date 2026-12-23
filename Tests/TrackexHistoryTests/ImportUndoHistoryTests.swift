import Foundation
import Testing
import TrackexCore
import TrackexImport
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

    @Test func undonePointsAreGoneFromAManagedReadBeforeTheHubConfirms() async throws {
        let rig = try Rig()
        let gpx = gpxWalk()
        await rig.hub.setDay(day2, [.init(nil, walk(on: day2) + gpx, nil, "p-1")])
        await rig.hub.setRecoveryPosition(HubRecoveryPosition(identity: "fixture", generation: 2, revision: 10))
        #expect(try await rig.history.day(day2).value.points.contains { $0.source == .gpx })

        _ = try await importAndUndo(rig, gpx)
        let after = try await rig.history.day(day2)
        #expect(after.origin == .hub)
        #expect(after.value.points.allSatisfy { $0.source == .phone })
        #expect(after.value.points.count == walk(on: day2).count)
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
    /// The reviewer's offline case: the cached reply holds a prefix and the span an undo removed, and the
    /// next surviving point of the same source is still pending on the phone. Day detail must not draw or
    /// count an edge from the prefix across the undone span to that pending point.
    @Test func aPendingPointBeyondAnUndoneSpanStartsANewLineOffline() async throws {
        let rig = try Rig()
        let gpx = gpxWalk()
        let prefix = Array(gpx[0..<8])
        let span = Array(gpx[8..<13])
        let next = gpx[13]
        #expect(!next.breakBefore)
        await rig.hub.setDay(day2, [.init(nil, prefix + span, nil, "p-1")])
        _ = try await rig.history.day(day2)
        await rig.hub.setFailure(.unreachable)

        rig.clock.set(noon(day2) + 3_600)
        _ = try await rig.store.pointSink.importing(.gpx, title: "span.gpx")
            .commit(span, origin: .gpx(routeID: "span#0"), endOfStream: true)
        _ = try await rig.store.pointSink.importing(.gpx, title: "later.gpx")
            .commit([next], origin: .gpx(routeID: "later#0"), endOfStream: true)
        let run = try #require(try await rig.store.importRuns().first { $0.title == "span.gpx" })
        try await rig.store.undoImport(run.id)

        let detail = try await rig.history.day(day2)
        #expect(detail.origin == .cache)
        let points = detail.value.points
        #expect(points.count == prefix.count + 1)
        let last = try #require(points.last)
        #expect(last.timestamp == next.timestamp)
        #expect(last.breakBefore)
        #expect(points.dropLast().allSatisfy { $0.timestamp < span[0].timestamp })
    }

    /// Points on both sides of an undone key that are not adjacent to it keep their edge: only the pair
    /// that straddles the key is broken.
    @Test func onlyThePairStraddlingAnUndoneKeyIsBroken() async throws {
        let gpx = gpxWalk()
        let key = HistoryUndoneKey(
            milliseconds: Int64((gpx[5].timestamp.timeIntervalSince1970 * 1000).rounded()), source: .gpx, confirmedAt: nil)
        let merged = HistoryStore.breakAcrossUndone(Array(gpx[0..<5]) + Array(gpx[6..<9]), undone: [key])
        #expect(merged.map(\.breakBefore) == [false, false, false, false, false, true, false, false])
        let phone = walk(on: day2)
        let samePhone = HistoryStore.breakAcrossUndone(phone, undone: [key])
        #expect(samePhone.allSatisfy { !$0.breakBefore })
    }

    /// A legacy hub does not identify the reason for a break. It must survive even when a pending point
    /// moves the undo gap's derived break earlier: the hub break may be a genuine GPX segment start.
    @Test func aHubSegmentStartSurvivesAPendingPointInsideAnUndoGap() async throws {
        let gpx = gpxWalk()
        let key = HistoryUndoneKey(
            milliseconds: Int64((gpx[5].timestamp.timeIntervalSince1970 * 1000).rounded()), source: .gpx, confirmedAt: nil)
        var hubAfter = gpx[7]
        hubAfter.breakBefore = true
        let hub = Array(gpx[0..<5]) + [hubAfter, gpx[8]]
        let points = HistoryStore.dayPoints(hub: hub, pending: [gpx[6]], undone: [key])
        #expect(points.map(\.timestamp) == (Array(gpx[0..<5]) + Array(gpx[6..<9])).map(\.timestamp))
        #expect(points.map(\.breakBefore) == [false, false, false, false, false, true, true, false])
        let segments = RouteSegments.split(points)
        #expect(segments.map(\.count) == [5, 1, 2])
        let expectedDistance = zip(gpx[0..<4], gpx[1..<5]).reduce(0.0) { $0 + $1.0.distance(to: $1.1) }
            + gpx[7].distance(to: gpx[8])
        #expect(abs(DayStats(points: points).distanceMetres - expectedDistance) < 0.001)
        let export = try #require(GPXExporter.data(for: day2, points: points, clipCircles: []))
        let xml = try #require(String(bytes: export, encoding: .utf8))
        let exportedRuns = xml.components(separatedBy: "<trkseg>").dropFirst()
        #expect(exportedRuns.map { $0.components(separatedBy: "<trkpt ").count - 1 } == [5, 1, 2])

        // With nothing pending inside the gap the hub's break stays where it was.
        let alone = HistoryStore.dayPoints(hub: hub, pending: [], undone: [key])
        #expect(alone.map(\.breakBefore) == [false, false, false, false, false, true, false])
    }

    /// M3: a late Watch transfer re-queues an acknowledged successor S as its privacy gap's carrier. Until the
    /// carrier is acknowledged the hub copy of S (no break) and the pending copy (break) share a time and install;
    /// day detail must not join the point before the gap to S, in the drawn segments or the distance.
    @Test func aRequeuedWatchGapCarrierBreaksTheLineBeforeItsHubCopy() throws {
        let watch = walk(on: day2, count: 4).map { point in
            var point = point
            point.source = .watch
            return point
        }
        var carrier = watch[2]
        carrier.breakBefore = true
        carrier.uploadDeviceID = "watch-install-a"
        let points = HistoryStore.dayPoints(hub: watch, pending: [carrier], undone: [])
        let segments = RouteSegments.split(points)
        #expect(segments.map { $0.map(\.timestamp) } == [
            [watch[0].timestamp, watch[1].timestamp], [watch[2].timestamp, watch[2].timestamp, watch[3].timestamp]
        ])
        let expectedDistance = watch[0].distance(to: watch[1]) + watch[2].distance(to: watch[3])
        #expect(abs(DayStats(points: points).distanceMetres - expectedDistance) < 0.001)
    }

    /// R2: a pending fix from another Watch install shares a time with a hub fix that carries a privacy break. The
    /// pending fix sorts first, so the break must come with it: no segment is drawn or counted across the deleted span.
    @Test func aPendingFixFromAnotherWatchKeepsTheHubPrivacyBreakAtTheSameTime() throws {
        var watch = walk(on: day2, count: 4).map { point in
            var point = point
            point.source = .watch
            return point
        }
        watch[2].breakBefore = true
        var other = watch[2]
        other.breakBefore = false
        other.latitude += 0.0001
        other.uploadDeviceID = "watch-install-b"
        let points = HistoryStore.dayPoints(hub: watch, pending: [other], undone: [])
        let segments = RouteSegments.split(points)
        #expect(segments.map { $0.map(\.timestamp) } == [
            [watch[0].timestamp, watch[1].timestamp], [watch[2].timestamp], [watch[2].timestamp, watch[3].timestamp]
        ])
        #expect(segments[1].first?.latitude == other.latitude)
        let expectedDistance = watch[0].distance(to: watch[1]) + watch[2].distance(to: watch[3])
        #expect(abs(DayStats(points: points).distanceMetres - expectedDistance) < 0.001)
    }
}
