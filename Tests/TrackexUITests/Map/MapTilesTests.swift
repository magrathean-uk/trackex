import CoreGraphics
import Foundation
import MapKit
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// A tile source with a fixed refresh answer and tiles in memory.
private final class StubTiles: RouteTileProviding, @unchecked Sendable {
    let answer: Mutex<RouteTileRefresh>
    let tiles: Mutex<[RouteTileKey: RouteTile]>
    let trims = Mutex(0)

    init(_ answer: RouteTileRefresh, tiles: [RouteTile] = []) {
        self.answer = Mutex(answer)
        self.tiles = Mutex(Dictionary(uniqueKeysWithValues: tiles.map { ($0.key, $0) }))
    }

    func cachedTile(_ key: RouteTileKey) -> RouteTile? { tiles.withLock { $0[key] } }
    func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] { [] }
    func refresh() async -> RouteTileRefresh { answer.withLock { $0 } }
    func trimMemory() { trims.withLock { $0 += 1 } }
}

/// One long line per day, `vertices` vertices each.
private func bigHistory(days: Int, vertices: Int) -> [DayTrack] {
    (0..<days).map { index in
        let date = LocalDay(year: 2025, month: 1 + index / 28, day: 1 + index % 28)!
        let metres = (0..<vertices).map { (Double($0) * 10, Double(index) * 50) }
        return DayTrack(date: date, lines: [MapFixture.line(metres)])
    }
}

private func tile(_ key: RouteTileKey, _ segments: [[Int16]]) -> RouteTile {
    RouteTile(key: key, segments: RouteTileSegment.bytes(segments.map { RouteTileSegment(x1: $0[0], y1: $0[1], x2: $0[2], y2: $0[3]) }))
}

@MainActor
@Suite struct MapTilesTests {
    private let pendingDay = LocalDay("2025-06-01")!
    private var pending: [DayTrack] { [DayTrack(date: pendingDay, lines: [MapFixture.line([(0, 0), (100, 100)])])] }

    private func model(
        history: [DayTrack], answer: RouteTileRefresh, origin: HistoryOrigin = .hub
    ) async -> (MapModel, StubTiles) {
        let stub = MapStubHistory(levels: [MapSimplification.coarsest: history])
        await stub.setOrigin(origin)
        let tiles = StubTiles(answer)
        let model = MapModel(history: stub, zones: nil, tiles: tiles)
        await model.load()
        return (model, tiles)
    }

    @Test func aLargeAllTimeHistoryDrawsFromTilesWithTodayAndPendingOnTop() async {
        let history = bigHistory(days: 30, vertices: 1_000)
        let today = history[3].date
        let (model, _) = await model(history: history, answer: RouteTileRefresh(tilesAllowed: true, pending: pending))
        #expect(model.drawsFromTiles)
        let drawn = model.locallyDrawnDays(today: today)
        #expect(drawn.map(\.date) == [today, pendingDay])
        // Tap-to-day still walks the loaded tracks, and finds pending days too.
        let hit = model.open(at: MapFixture.coordinate(50, 50), toleranceMetres: 20)
        #expect(hit == pendingDay)
    }

    @Test func aSmallHistoryASpeedMapOrAPeriodIsDrawnLocally() async {
        let (small, _) = await model(history: bigHistory(days: 3, vertices: 100), answer: .init(tilesAllowed: true, pending: []))
        #expect(!small.drawsFromTiles)
        #expect(small.locallyDrawnDays(today: nil).count == 3)

        let (speed, _) = await model(history: bigHistory(days: 30, vertices: 1_000), answer: .init(tilesAllowed: true, pending: []))
        speed.colourBySpeed = true
        #expect(!speed.drawsFromTiles)

        let (period, _) = await model(history: bigHistory(days: 30, vertices: 1_000), answer: .init(tilesAllowed: true, pending: []))
        period.selectPeriod(.month)
        #expect(!period.drawsFromTiles)
    }

    @Test func offlineTheSavedHistoryIsDrawnLocallyWithPendingPoints() async {
        let history = bigHistory(days: 30, vertices: 1_000)
        let (model, _) = await model(
            history: history, answer: RouteTileRefresh(tilesAllowed: true, pending: pending), origin: .cache)
        #expect(model.isStale)
        #expect(!model.drawsFromTiles)
        #expect(model.locallyDrawnDays(today: nil).count == 31)
    }

    @Test func anUnconfirmedDeletionKeepsTheMapOnLocalDrawing() async {
        let (model, _) = await model(history: bigHistory(days: 30, vertices: 1_000), answer: .none)
        #expect(!model.drawsFromTiles)
    }

    @Test func aMemoryWarningTrimsTheTileCache() async {
        let (model, tiles) = await model(history: bigHistory(days: 3, vertices: 10), answer: .none)
        model.trimForBackground()
        #expect(tiles.trims.withLock { $0 } == 1)
    }

    @Test func theTileZoomFollowsTheMapScaleWithinTheHubsRange() {
        // A 512-pixel tile at zoom z shown one pixel per point: zoomScale = 512 * 2^z / 2^28.
        for z in Int32(2)...16 {
            let scale = MKZoomScale(512 * pow(2, Double(z)) / MKMapRect.world.width)
            #expect(RouteTileGeometry.dataZoom(for: scale) == z)
        }
        #expect(RouteTileGeometry.dataZoom(for: 1) == 16)
        #expect(RouteTileGeometry.dataZoom(for: 1e-9) == 2)
        let key = RouteTileKey(z: 10, x: 5, y: 7)!
        #expect(RouteTileGeometry.keys(in: RouteTileGeometry.mapRect(key), zoom: 10) == [key])
        #expect(RouteTileGeometry.keys(in: .world, zoom: 10).isEmpty)
    }

    @Test func aSaturatedTileIsDrawnFromItsZoom12AncestorAndAMissingOneFromACachedParent() {
        let key = RouteTileKey(z: 13, x: 4_096, y: 2_048)!
        let parent = key.ancestor(levels: 1)!
        let full = tile(key, Array(repeating: [1, 1, 2, 2], count: RouteTilePayload.segmentBudget))
        let coarse = tile(parent, [[0, 0, 10, 10]])
        let cache = [key: full, parent: coarse]
        #expect(RouteTileGeometry.drawable([key], from: { cache[$0] }).map(\.key) == [parent])
        #expect(RouteTileGeometry.toLoad([key], from: { cache[$0] }) == [key, parent])
        let sibling = RouteTileKey(z: 13, x: 4_097, y: 2_048)!
        #expect(RouteTileGeometry.drawable([key, sibling], from: { cache[$0] }).map(\.key) == [parent])
        let light = tile(key, [[5, 5, 6, 6]])
        #expect(RouteTileGeometry.drawable([key], from: { [key: light][$0] }).map(\.key) == [key])
    }

    @Test func segmentsAreMappedToMapPointsAndCulledToTheDrawRect() {
        let key = RouteTileKey(z: 10, x: 2, y: 3)!
        let rect = RouteTileGeometry.mapRect(key)
        let pixel = rect.width / 512
        let t = tile(key, [[0, 0, 256, 0], [400, 400, 500, 500]])
        func points(_ path: CGPath) -> [CGPoint] {
            var result: [CGPoint] = []
            path.applyWithBlock { element in
                if element.pointee.type == .moveToPoint || element.pointee.type == .addLineToPoint {
                    result.append(element.pointee.points[0])
                }
            }
            return result
        }
        let origin = MKMapPoint(x: rect.minX, y: rect.minY)
        let whole = points(RouteTileGeometry.path(of: t, within: rect, padding: 0, origin: origin))
        #expect(whole == [
            CGPoint(x: 0, y: 0), CGPoint(x: 256 * pixel, y: 0),
            CGPoint(x: 400 * pixel, y: 400 * pixel), CGPoint(x: 500 * pixel, y: 500 * pixel)
        ])
        let corner = MKMapRect(x: rect.minX, y: rect.minY, width: rect.width / 4, height: rect.height / 4)
        let culled = points(RouteTileGeometry.path(of: t, within: corner, padding: 0, origin: origin))
        #expect(culled == [CGPoint(x: 0, y: 0), CGPoint(x: 256 * pixel, y: 0)])
    }

    /// Zone safety: the circles cut out of the context before tiles are stroked leave no lit pixel
    /// inside a zone, as for the glow lines.
    @Test func clipCirclesLeaveNoTilePixelLitInsideAZone() throws {
        let size = 64
        let context = try #require(CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        struct Flat: GlowProjection {
            func point(for coordinate: Coordinate) -> CGPoint { CGPoint(x: coordinate.longitude, y: coordinate.latitude) }
            func unitsPerMetre(at coordinate: Coordinate) -> CGFloat { 1 }
        }
        let zone = ZoneCircle(centre: Coordinate(latitude: 32, longitude: 32), radiusMetres: 12)
        GlowRenderCore.clipOut([zone], projection: Flat(), in: context)
        context.setStrokeColor(TTRoute.glow)
        context.setLineWidth(6)
        context.move(to: CGPoint(x: 0, y: 32))
        context.addLine(to: CGPoint(x: 64, y: 32))
        context.strokePath()
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { pixels[(y * size + x) * 4 + 3] }
        #expect(alpha(32, 32) == 0)
        #expect(alpha(25, 32) == 0)
        #expect(alpha(4, 32) > 0)
    }
}
