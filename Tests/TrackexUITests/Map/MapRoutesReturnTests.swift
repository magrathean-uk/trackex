#if os(iOS) || os(macOS)
import MapKit
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// A2: "Show My Routes" shows only when there is history and none of it is in view.
@MainActor
@Suite struct MapRoutesReturnTests {
    private let history = MKMapRect(x: 1_000, y: 1_000, width: 500, height: 500)

    @Test func showsWhenTheViewLeftTheHistory() {
        let away = MKMapRect(x: 10_000, y: 10_000, width: 300, height: 600)
        #expect(MapRoutesReturn.shows(visible: away, routeBounds: history, drawnInView: nil))
        #expect(MapRoutesReturn.shows(visible: away, routeBounds: history, drawnInView: false))
    }

    @Test func showsInsideTheBoxOnlyWhenWhatIsDrawnThereIsKnownEmpty() {
        let inside = MKMapRect(x: 1_100, y: 1_100, width: 50, height: 100)
        #expect(MapRoutesReturn.shows(visible: inside, routeBounds: history, drawnInView: false))
        #expect(!MapRoutesReturn.shows(visible: inside, routeBounds: history, drawnInView: true))
        // A tile still loading: wait rather than flash the control.
        #expect(!MapRoutesReturn.shows(visible: inside, routeBounds: history, drawnInView: nil))
    }

    /// F-047: the box around the routes can be long work, so a route known to be in view answers without it.
    @Test func theBoxIsNotAskedForWhileARouteIsInView() {
        var asked = 0
        func box() -> MKMapRect {
            asked += 1
            return history
        }
        let inside = MKMapRect(x: 1_100, y: 1_100, width: 50, height: 100)
        let hidden = !MapRoutesReturn.shows(visible: inside, routeBounds: box(), drawnInView: true)
        #expect(hidden)
        #expect(asked == 0)
        let shows = MapRoutesReturn.shows(visible: inside, routeBounds: box(), drawnInView: false)
        #expect(shows)
        #expect(asked == 1)
    }

    @Test func neverWithoutHistoryOrAView() {
        let view = MKMapRect(x: 0, y: 0, width: 300, height: 600)
        #expect(!MapRoutesReturn.shows(visible: view, routeBounds: .null, drawnInView: false))
        #expect(!MapRoutesReturn.shows(visible: .null, routeBounds: history, drawnInView: false))
    }

    @Test func theModelCountsFramingRequests() async {
        let model = MapModel(history: MapStubHistory(levels: [:]), zones: nil)
        #expect(model.framingRequest == 0)
        model.showMyRoutes()
        model.showMyRoutes()
        #expect(model.framingRequest == 2)
    }

    /// APP-12: a cached tile in view whose routes all lie outside the visible part of it draws nothing there.
    @Test func aTileWhoseRoutesAreOffScreenCountsAsNothingDrawn() async throws {
        let key = try #require(RouteTileKey(z: 12, x: 2048, y: 1360))
        let pixels = Int16(RouteTileGeometry.tilePixels)
        // One segment in the tile's left eighth; the view below is its right half.
        let segment = RouteTileSegment(x1: 2, y1: pixels / 2, x2: pixels / 8, y2: pixels / 2)
        let tile = RouteTile(key: key, segments: RouteTileSegment.bytes([segment]))
        let area = RouteTileGeometry.mapRect(key)
        let mid = MKMapPoint(x: area.minX + area.width * 0.065, y: area.midY).coordinate
        let zone = ZoneCircle(centre: Coordinate(latitude: mid.latitude, longitude: mid.longitude), radiusMetres: 50_000)
        func drawing(under circles: [ZoneCircle]) async -> (MapModel, MapOverlayDriver) {
            let tiles = StubTiles(RouteTileRefresh(tilesAllowed: true, pending: []), tiles: [tile])
            let model = MapModel(
                history: MapStubHistory(
                    levels: [MapSimplification.coarsest: bigHistory(days: 30, vertices: 1_000)], circles: circles),
                zones: nil, tiles: tiles)
            await model.load()
            let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
            driver.refresh(model, wantsBounds: false)
            return (model, driver)
        }
        let (model, driver) = await drawing(under: [])
        #expect(model.drawsFromTiles)
        let right = MKMapRect(x: area.midX, y: area.minY, width: area.width / 2, height: area.height)
        let zoomScale = MKZoomScale(RouteTileGeometry.tilePixels / area.width)
        #expect(driver.routesDrawn(in: right, zoomScale: zoomScale, model: model) == false)
        let left = MKMapRect(x: area.minX, y: area.minY, width: area.width / 2, height: area.height)
        #expect(driver.routesDrawn(in: left, zoomScale: zoomScale, model: model) == true)
        // Under a zone, the same segment is not drawn either.
        let (zoned, zonedDriver) = await drawing(under: [zone])
        #expect(zonedDriver.routesDrawn(in: left, zoomScale: zoomScale, model: zoned) == false)
    }

}

@Suite struct MapRoutesReturnArrivalTests {
    /// APP-12: a tile arriving tells the map to judge again whether any route is in view, even an empty one.
    @Test func anArrivedTileAsksForTheRoutesInViewAgain() async throws {
        let key = try #require(RouteTileKey(z: 10, x: 512, y: 340))
        let tiles = ArrivingTiles()
        let renderer = RouteTileOverlayRenderer(overlay: RouteTileOverlay(), tiles: tiles)
        renderer.show(enabled: true, clipCircles: [], revision: 1, generation: 1)
        let asked = Mutex(0)
        renderer.onTilesArrived = { asked.withLock { $0 += 1 } }
        let rect = RouteTileGeometry.mapRect(key)
        let context = try #require(CGContext(
            data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        renderer.draw(rect, zoomScale: MKZoomScale(256 / rect.size.width), in: context)
        // The order that matters: the empty tile arrives, then the map is told. No elapsed time is asserted.
        try await requireEvent("the map was asked to judge the routes in view after an empty tile arrived") {
            asked.withLock { $0 } > 0
        }
        renderer.stopLoading()
    }
}

/// Every key asked for arrives empty.
final class ArrivingTiles: RouteTileProviding, Sendable {
    let arrived = Mutex(Set<RouteTileKey>())
    func cachedTile(_ key: RouteTileKey) -> RouteTile? {
        arrived.withLock { $0.contains(key) } ? RouteTile(key: key, segments: Data()) : nil
    }
    func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] {
        arrived.withLock { $0.formUnion(keys) }
        return keys
    }
    func refresh() async -> RouteTileRefresh { .none }
    func trimMemory() {}

    @MainActor private func driver(for tiles: [RouteTile]) async -> (MapModel, MapOverlayDriver) {
        let stub = StubTiles(RouteTileRefresh(tilesAllowed: true, pending: []), tiles: tiles)
        let model = MapModel(
            history: MapStubHistory(levels: [MapSimplification.coarsest: bigHistory(days: 30, vertices: 1_000)]),
            zones: nil, tiles: stub)
        await model.load()
        let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
        driver.refresh(model, wantsBounds: false)
        return (model, driver)
    }

    /// APP-12: a diagonal whose bounding box overlaps the view but whose line misses it draws nothing there.
    @MainActor @Test func aDiagonalMissingTheViewCountsAsNothingDrawn() async throws {
        let key = try #require(RouteTileKey(z: 12, x: 2048, y: 1360))
        let pixels = Int16(RouteTileGeometry.tilePixels)
        let tile = RouteTile(key: key, segments: RouteTileSegment.bytes([
            RouteTileSegment(x1: 2, y1: pixels / 2, x2: pixels - 2, y2: pixels - 2)]))
        let area = RouteTileGeometry.mapRect(key)
        let (model, driver) = await driver(for: [tile])
        let view = MKMapRect(x: area.minX + area.width * 0.75, y: area.minY + area.height * 0.5,
                             width: area.width * 0.25, height: area.height * 0.1)
        let zoomScale = MKZoomScale(RouteTileGeometry.tilePixels / area.width)
        #expect(driver.routesDrawn(in: view, zoomScale: zoomScale, model: model) == false)
    }

    /// APP-12: a tile not in memory whose cached parent stands in for it counts with what the stand-in draws.
    @MainActor @Test func aStandInParentCounts() async throws {
        let key = try #require(RouteTileKey(z: 12, x: 2048, y: 1360))
        let parent = try #require(key.ancestor(levels: 1))
        let pixels = Int16(RouteTileGeometry.tilePixels)
        // In the parent's top-left quadrant, which is `key`'s area, in its left half.
        let tile = RouteTile(key: parent, segments: RouteTileSegment.bytes([
            RouteTileSegment(x1: 2, y1: pixels / 4, x2: pixels / 16, y2: pixels / 4)]))
        let area = RouteTileGeometry.mapRect(key)
        let (model, driver) = await driver(for: [tile])
        let left = MKMapRect(x: area.minX, y: area.minY, width: area.width / 2, height: area.height)
        let zoomScale = MKZoomScale(RouteTileGeometry.tilePixels / area.width)
        #expect(driver.routesDrawn(in: left, zoomScale: zoomScale, model: model) == true)
    }

    /// APP-12: a local route whose bounding box overlaps the view but whose line misses it draws nothing there.
    @MainActor @Test func aLocalDiagonalMissingTheViewCountsAsNothingDrawn() async throws {
        let line = MapFixture.line([(-1000, -1000), (1000, 1000)])
        let model = MapModel(
            history: MapStubHistory(levels: [MapSimplification.coarsest: [DayTrack(date: MapFixture.day("2026-05-01"), lines: [line])]]),
            zones: nil)
        await model.load()
        let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
        driver.refresh(model, wantsBounds: false)
        // A new base is prepared off the main actor (#301): wait for it to land.
        for _ in 0..<300 where driver.currentContent.bounds.isNull { try await Task.sleep(for: .milliseconds(10)) }
        func point(_ east: Double, _ north: Double) -> MKMapPoint {
            let c = MapFixture.coordinate(east, north)
            return MKMapPoint(CLLocationCoordinate2D(latitude: c.latitude, longitude: c.longitude))
        }
        let corner = point(600, -900), far = point(900, -600)
        let view = MKMapRect(x: corner.x, y: far.y, width: far.x - corner.x, height: corner.y - far.y)
        let nw = point(-50, 50), se = point(50, -50)
        let crossing = MKMapRect(x: nw.x, y: nw.y, width: se.x - nw.x, height: se.y - nw.y)
        #expect(!driver.currentContent.tracks(intersecting: view).isEmpty, "the line's box does overlap the view")
        #expect(driver.routesDrawn(in: view, zoomScale: 1, model: model) == false)
        #expect(driver.routesDrawn(in: crossing, zoomScale: 1, model: model) == true)
    }
}
#endif
