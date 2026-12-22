import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHistory

/// The deletion state the phone store reports, and the cache following a real day deletion, import
/// undo and the hub's confirmation of each.
@Suite struct RouteTileDeletionStoreTests {
    @Test func aDayDeletionHoldsTilesBackUntilConfirmedAndEachStepDropsTheCache() async throws {
        let rig = try Rig()
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a1\"")
        let directory = TempDirectory()
        let tiles = RouteTileStore(
            hub: hub, directory: directory.url, limits: .forDevice(),
            deletionState: { try await rig.store.routeTileDeletionState() })
        #expect(await tiles.refresh().tilesAllowed)
        _ = await tiles.load([keyA])

        let ticket = try await rig.store.deleteLocally(.day(day1))
        #expect(await !tiles.refresh().tilesAllowed)
        #expect(tiles.cachedTile(keyA) == nil)

        _ = await tiles.load([keyA])
        try await rig.store.markInFlight(ticket.id.rawValue)
        #expect(await !tiles.refresh().tilesAllowed)
        try await rig.store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 21)
        #expect(await tiles.refresh().tilesAllowed)
        #expect(tiles.cachedTile(keyA) == nil)
    }

    @Test func anAreaDeletionDropsTheCacheAndHoldsTilesBackUntilConfirmed() async throws {
        let rig = try Rig()
        let before = try await rig.store.routeTileDeletionState()
        let ticket = try await rig.store.deleteLocally(.area(deletedCircle))
        let after = try await rig.store.routeTileDeletionState()
        #expect(after.fingerprint != before.fingerprint)
        #expect(after.hasUnconfirmed)
        try await rig.store.markInFlight(ticket.id.rawValue)
        try await rig.store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 3)
        let confirmed = try await rig.store.routeTileDeletionState()
        #expect(confirmed.fingerprint != after.fingerprint)
        #expect(!confirmed.hasUnconfirmed)
    }

    @Test func anImportUndoHoldsTilesBackUntilTheHubConfirmsIt() async throws {
        let rig = try Rig()
        rig.clock.set(noon(day2) + 3_600)
        let gpx = walk(on: day2).map { p in
            var p = p
            p.source = .gpx
            return p
        }
        _ = try await rig.store.pointSink.importing(.gpx, title: "walk.gpx")
            .commit(gpx, origin: .gpx(routeID: "walk#0"), endOfStream: true)
        let before = try await rig.store.routeTileDeletionState()
        let run = try #require(try await rig.store.importRuns().first)
        try await rig.store.undoImport(run.id)
        let after = try await rig.store.routeTileDeletionState()
        #expect(after.fingerprint != before.fingerprint)
        #expect(after.hasUnconfirmed)
    }

    @Test func pendingPointsComeBackAsDayTracksForTheMap() async throws {
        let rig = try Rig()
        let points = walk(on: day2) + walk(on: day10)
        _ = try await rig.store.pointSink.commit(points, origin: .phone, endOfStream: true)
        let directory = TempDirectory()
        let tiles = RouteTileStore(tiles: TileHub(), hub: rig.hub, store: rig.store, directory: directory.url)
        let refresh = await tiles.refresh()
        #expect(refresh.pending.map(\.date) == [day2, day10])
        #expect(refresh.pending.allSatisfy { $0.lines.count == 1 && $0.lines[0].coordinates.count == 21 })
    }

    @Test func theMapReadsOnlyTheNewestPendingPoints() async throws {
        let rig = try Rig()
        _ = try await rig.store.pointSink.commit(walk(on: day2) + walk(on: day10), origin: .phone, endOfStream: true)
        let directory = TempDirectory()
        // An offline import of millions stands behind the limit; here 21 of 42 points.
        let tiles = RouteTileStore(tiles: TileHub(), hub: rig.hub, store: rig.store, directory: directory.url, pendingLimit: 21)
        let refresh = await tiles.refresh()
        #expect(refresh.pending.map(\.date) == [day10])
        #expect(refresh.pending.first?.lines.first?.coordinates.count == 21)
        #expect(try await rig.store.recentPendingPoints(limit: 3).map(\.timestamp) == walk(on: day10).suffix(3).map(\.timestamp))
    }

    @Test func pendingRunsBreakAtLongGapsAndJumps() {
        let start = makePoint(noon(day1), metresNorth: 0)
        let near = makePoint(noon(day1) + 30, metresNorth: 30)
        let late = makePoint(noon(day1) + 30 + 301, metresNorth: 60)
        let later = makePoint(noon(day1) + 400, metresNorth: 90)
        let far = makePoint(noon(day1) + 430, metresNorth: 6_000)
        let farther = makePoint(noon(day1) + 460, metresNorth: 6_030)
        let lines = PendingTracks.days(from: [start, near, late, later, far, farther]).first?.lines ?? []
        #expect(lines.map(\.coordinates.count) == [2, 2, 2])
    }

    @Test func pendingRunsEndAtVisitMarkersAndAgreeWithDayRouteSplit() async throws {
        func visit(_ time: TimeInterval, north: Double, _ event: PointEvent) -> Point {
            var point = makePoint(time, metresNorth: north)
            point.event = event
            return point
        }
        let t = noon(day1)
        let points = [
            makePoint(t, metresNorth: 0), makePoint(t + 30, metresNorth: 30),
            visit(t + 45, north: 400, .arrived),
            makePoint(t + 60, metresNorth: 60), makePoint(t + 90, metresNorth: 90),
            visit(t + 100, north: 500, .left),
            makePoint(t + 120, metresNorth: 120)
        ]
        let lines = PendingTracks.days(from: points).first?.lines ?? []
        #expect(lines.map(\.coordinates.count) == [2, 2])
        #expect(lines.flatMap(\.coordinates).allSatisfy { $0.latitude < north(200) })
        #expect(lines.map(\.coordinates) == RouteSegments.split(points).filter { $0.count >= 2 }.map { $0.map(\.coordinate) })
        // Visits alone draw nothing.
        #expect(PendingTracks.days(from: [visit(t, north: 0, .arrived), visit(t + 30, north: 30, .left)]).isEmpty)

        // The same through the store, with the bounded window starting on a visit.
        let rig = try Rig()
        _ = try await rig.store.pointSink.commit(points, origin: .phone, endOfStream: true)
        let recent = try await rig.store.recentPendingPoints(limit: 5)
        let windowed = PendingTracks.days(from: recent).first?.lines ?? []
        #expect(windowed.map(\.coordinates.count) == [2])
        #expect(windowed.flatMap(\.coordinates).allSatisfy { $0.latitude < north(200) })
    }
}
