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
        let directory = TempDirectory()
        let tiles = try await storeWithALoadedTile(rig, directory)
        let before = try await rig.store.routeTileDeletionState()
        let ticket = try await rig.store.deleteLocally(.area(deletedCircle))
        let after = try await rig.store.routeTileDeletionState()
        #expect(after.fingerprint != before.fingerprint)
        #expect(after.hasUnconfirmed)
        #expect(await !tiles.refresh().tilesAllowed)
        #expect(tiles.cachedTile(keyA) == nil)
        _ = await tiles.load([keyA])
        try await rig.store.markInFlight(ticket.id.rawValue)
        try await rig.store.acknowledgeDelete(ticket.id.rawValue, hubDeleted: 3)
        let confirmed = try await rig.store.routeTileDeletionState()
        #expect(confirmed.fingerprint != after.fingerprint)
        #expect(!confirmed.hasUnconfirmed)
        #expect(await tiles.refresh().tilesAllowed)
        #expect(tiles.cachedTile(keyA) == nil, "the tile loaded before the confirmation is gone")
    }

    /// A tile store following the phone store of `rig`, with `keyA` in memory.
    private func storeWithALoadedTile(_ rig: Rig, _ directory: TempDirectory) async throws -> RouteTileStore {
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a1\"")
        let tiles = RouteTileStore(
            hub: hub, directory: directory.url, limits: .forDevice(),
            deletionState: { try await rig.store.routeTileDeletionState() })
        #expect(await tiles.refresh().tilesAllowed)
        _ = await tiles.load([keyA])
        try #require(tiles.cachedTile(keyA) != nil)
        return tiles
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
        let directory = TempDirectory()
        let tiles = try await storeWithALoadedTile(rig, directory)
        let before = try await rig.store.routeTileDeletionState()
        let run = try #require(try await rig.store.importRuns().first)
        try await rig.store.undoImport(run.id)
        let after = try await rig.store.routeTileDeletionState()
        #expect(after.fingerprint != before.fingerprint)
        #expect(after.hasUnconfirmed)
        #expect(await !tiles.refresh().tilesAllowed)
        #expect(tiles.cachedTile(keyA) == nil)

        _ = await tiles.load([keyA])
        let undo = try #require(try await rig.store.pendingDeletes().first)
        try await rig.store.markInFlight(undo.id)
        try await rig.store.acknowledgeDelete(undo.id, hubDeleted: gpx.count)
        #expect(await tiles.refresh().tilesAllowed, "a confirmed undo does not hold tiles back for good")
        #expect(tiles.cachedTile(keyA) == nil)
    }

    /// F-256: the wiring the app uses, with a paired hub: pairing, the recovery status and the phone's deletions.
    @Test func theAppsInitialiserDrawsTilesForAPairedHubAndFollowsARealDeletion() async throws {
        let rig = try Rig()
        let hub = TileHub()
        await hub.set(keyA, segments: 2, etag: "\"a1\"")
        let directory = TempDirectory()
        let tiles = RouteTileStore(tiles: hub, hub: rig.hub, store: rig.store, directory: directory.url)
        #expect(await !tiles.refresh().tilesAllowed, "not paired")
        await rig.hub.setPaired(true)
        #expect(await tiles.refresh().tilesAllowed)
        _ = await tiles.load([keyA])
        #expect(tiles.cachedTile(keyA)?.segmentCount == 2)

        _ = try await rig.store.deleteLocally(.day(day1))
        #expect(await !tiles.refresh().tilesAllowed)
        #expect(tiles.cachedTile(keyA) == nil)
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
        // A pause the hub and the Day screen draw through (F-043), then one just over their limit.
        let paused = makePoint(noon(day1) + 30 + 301, metresNorth: 60)
        let late = makePoint(noon(day1) + 331 + 601, metresNorth: 90)
        let later = makePoint(noon(day1) + 960, metresNorth: 120)
        let far = makePoint(noon(day1) + 990, metresNorth: 6_000)
        let farther = makePoint(noon(day1) + 1_020, metresNorth: 6_030)
        let lines = PendingTracks.days(from: [start, near, paused, late, later, far, farther]).first?.lines ?? []
        #expect(lines.map(\.coordinates.count) == [3, 2, 2])
    }

    /// F-073: the Watch records along with the phone. Its points within reach of a phone point are hidden, as on
    /// the hub and the Day screen, and do not cut the phone's line; past the phone's last point they take over.
    @Test func overlappingSourcesDrawTheLinesTheDayScreenDraws() {
        let t = noon(day1)
        let phone = (0..<10).map { makePoint(t + Double($0) * 30, metresNorth: Double($0) * 30) }
        let watch = (0..<20).map { makePoint(t + 15 + Double($0) * 30, metresNorth: 15 + Double($0) * 30, source: .watch) }
        let points = phone + watch
        let lines = PendingTracks.days(from: points).first?.lines ?? []
        #expect(lines.map(\.source) == [.phone, .watch])
        #expect(lines.first?.coordinates == phone.map(\.coordinate), "one continuous phone line")
        let dayScreen = RouteSegments.split(DisplayedPoints.displayed(points)).filter { $0.count >= 2 }
        #expect(lines.map(\.coordinates) == dayScreen.map { $0.map(\.coordinate) })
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
