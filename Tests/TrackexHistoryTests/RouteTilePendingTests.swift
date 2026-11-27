import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHistory

/// The pending layer of the map refresh: segment breaks and purges (#133, #151).
@Suite struct RouteTilePendingTests {
    @Test(arguments: [true, false])
    func aPurgeDuringRefreshDiscardsEarlierPendingLines(purged: Bool) async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("fixtures/history/valid/overland-batch--zone-day.json")
        let raw = try OverlandCodec.decodePoints(Data(contentsOf: fixture))
        let points = Array(raw.filter { $0.source == .phone }.prefix(4))
        let first = try #require(points.first)
        let circle = ZoneCircle(centre: first.coordinate, radiusMetres: 20)
        let rig = try Rig()
        rig.clock.set(try #require(points.last).timestamp.timeIntervalSince1970 + 1)
        _ = try await rig.store.pointSink.commit(points, origin: .phone, endOfStream: true)
        let hub = ScriptedHub {
            if purged { _ = try? await rig.store.deleteLocally(.area(circle)) }
        }
        let tiles = RouteTileStore(tiles: TileHub(), hub: hub, store: rig.store, directory: rig.directory.url)

        let refresh = await tiles.refresh()
        #expect(try await rig.store.routeTileDeletionState().hasUnconfirmed == purged)
        #expect(refresh.pending.isEmpty == purged)
    }

    @Test(arguments: [true, false])
    func pendingMapKeepsTrackSegmentsSeparate(storedBreak: Bool) async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("fixtures/history/valid/overland-batch--zone-day.json")
        let raw = try OverlandCodec.decodePoints(Data(contentsOf: fixture))
        var points = Array(raw.filter { $0.source == .phone }.prefix(5))
        try #require(points.count == 5)
        let between = points.remove(at: 2)
        points[2].breakBefore = storedBreak

        let rig = try Rig()
        rig.clock.set(points[3].timestamp.timeIntervalSince1970 + 1)
        _ = try await rig.store.pointSink.commit(points, origin: .phone, endOfStream: true)
        if !storedBreak {
            let circle = ZoneCircle(centre: between.coordinate, radiusMetres: 20)
            _ = try await rig.store.deleteLocally(.area(circle))
        }
        let directory = TempDirectory()
        let tiles = RouteTileStore(tiles: TileHub(), hub: rig.hub, store: rig.store, directory: directory.url)
        let refresh = await tiles.refresh()
        #expect(refresh.pending.flatMap(\.lines).map { $0.coordinates.count } == [2, 2])
    }
}
