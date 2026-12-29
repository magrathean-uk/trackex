#if os(iOS) || os(macOS)
import Foundation
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// A payload v2 tile: each segment `[x1, y1, x2, y2, day index, visits]`, without a speed.
private func detailTile(_ key: RouteTileKey, days: [LocalDay], _ segments: [[Int]]) -> RouteTile {
    var data = Data()
    for s in segments {
        for v in s[0..<4] { withUnsafeBytes(of: Int16(v).littleEndian) { data.append(contentsOf: $0) } }
        withUnsafeBytes(of: UInt16(s[4]).littleEndian) { data.append(contentsOf: $0) }
        data.append(contentsOf: [255, UInt8(s[5])])
    }
    return RouteTile(key: key, segments: data, days: days, stride: 12)
}

/// Taps and "Show My Routes" ask about the tile segments that are drawn: the hub's copy of a day the phone strokes
/// itself is not one of them.
@MainActor
@Suite struct HiddenTileSegmentTests {
    private let older = LocalDay("2026-06-10")!
    private let hidden = LocalDay("2026-06-12")!
    private let zoom: Int32 = 16
    /// One tile pixel per point at `zoom`, at the middle of a tile.
    private let key = RouteTileKey(z: 16, x: 27_300, y: 30_900)!
    private var area: MKMapRect { RouteTileGeometry.mapRect(key) }
    private var tap: Coordinate {
        let middle = MKMapPoint(x: area.midX, y: area.midY).coordinate
        return Coordinate(latitude: middle.latitude, longitude: middle.longitude)
    }
    private var tolerance: Double {
        area.width / RouteTileGeometry.tilePixels / MKMapPointsPerMeterAtLatitude(tap.latitude) * RouteTileHitTest.tolerancePoints
    }

    private func hits(_ tile: RouteTile) -> [LocalDay] {
        RouteTileHitTest.hits(
            at: tap, toleranceMetres: tolerance, tiles: { $0 == tile.key ? tile : nil }, clipCircles: [], hiding: [hidden]
        ).map(\.day).sorted()
    }

    /// What the renderer strokes of the tile, asked of the return control's query too.
    private func isDrawn(_ tile: RouteTile) -> Bool {
        var budget = Int.max
        let drawn = !RouteTileGeometry.paths(
            of: tile, within: area, origin: MKMapPoint(x: 0, y: 0), byBand: true, budget: &budget, hiding: [hidden]).isEmpty
        #expect(MapOverlayDriver.drawsSegment(of: tile, in: area, clipCircles: [], hiding: [hidden]) == drawn)
        return drawn
    }

    @Test func aSegmentOnlyTheHiddenDayDrewIsNeitherTappedNorInView() {
        let tile = detailTile(key, days: [hidden], [[236, 258, 276, 258, 0, 1]])
        #expect(!isDrawn(tile))
        #expect(hits(tile).isEmpty)
        #expect(MapOverlayDriver.drawsSegment(of: tile, in: area, clipCircles: []), "the same tile draws once nothing is hidden")
    }

    @Test func anOlderLineUnderAHiddenOneIsTheOneTapped() {
        // The hidden day's copy 2 pixels from the tap, the older day's line 15 pixels from it.
        let tile = detailTile(key, days: [hidden, older], [[236, 258, 276, 258, 0, 1], [236, 271, 276, 271, 1, 1]])
        #expect(isDrawn(tile))
        #expect(hits(tile) == [older])
    }

    @Test func aRoadEarlierDaysTravelledTooStaysTappableAndInView() {
        let tile = detailTile(key, days: [hidden], [[236, 258, 276, 258, 0, 2]])
        #expect(isDrawn(tile))
        #expect(hits(tile) == [hidden], "the tile names its newest day alone")
    }

    @Test func aTileWithoutDaysIsInViewAndHasNoDayToTap() {
        let tile = RouteTile(key: key, segments: RouteTileSegment.bytes([RouteTileSegment(x1: 236, y1: 258, x2: 276, y2: 258)]))
        #expect(isDrawn(tile))
        #expect(hits(tile).isEmpty)
    }

    /// The same through the model and the driver, with today's line loaded and its hub copy in the tiles.
    @Test func theMapPassesTheDayItStrokesItselfToBothQueries() async throws {
        let today = try #require(MapTileMode.today())
        func map(_ segments: [[Int]]) async -> (MapModel, MapOverlayDriver) {
            let tile = detailTile(key, days: [today, older], segments)
            let local = DayTrack(date: today, lines: [MapFixture.line([(0, 0), (100, 0)])])
            let model = MapModel(
                history: MapStubHistory(levels: [MapSimplification.coarsest: bigHistory(days: 30, vertices: 1_000) + [local]]),
                zones: nil, tiles: StubTiles(RouteTileRefresh(tilesAllowed: true, pending: []), tiles: [tile]))
            await model.load()
            let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
            driver.refresh(model, wantsBounds: false)
            return (model, driver)
        }
        let scale = MKZoomScale(RouteTileGeometry.tilePixels / area.width)

        let (alone, aloneDriver) = await map([[236, 258, 276, 258, 0, 1]])
        #expect(alone.hubCopiesHidden(today: today) == [today])
        #expect(alone.open(at: tap, toleranceMetres: tolerance) == nil)
        #expect(aloneDriver.routesDrawn(in: area, zoomScale: scale, model: alone) == false)

        let (both, bothDriver) = await map([[236, 258, 276, 258, 0, 1], [236, 271, 276, 271, 1, 1]])
        #expect(both.open(at: tap, toleranceMetres: tolerance) == older)
        #expect(bothDriver.routesDrawn(in: area, zoomScale: scale, model: both) == true)
        aloneDriver.stop()
        bothDriver.stop()
    }
}

/// The first fit waits for the controls' size; what is withdrawn meanwhile is never framed.
@MainActor
@Suite struct WithdrawnFitTests {
    private func settle(_ driver: MapOverlayDriver, _ model: MapModel) async {
        for _ in 0..<500 where driver.currentContent.revision != model.contentRevision {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// What the map view does with a fit it has not made yet.
    private func fits(_ driver: MapOverlayDriver, _ model: MapModel, insets: Bool) -> MKMapRect? {
        guard let bounds = driver.firstFitBounds(model), MapFitLayout.initialFitReady(
            alreadyFitted: false, hasBounds: true, width: 375, awaitsInsets: true, hasInsets: insets) else { return nil }
        return bounds
    }

    @Test func aRulesHoldDropsTheWaitingFitAndTheRestoredRouteIsFramed() async throws {
        let stub = MapStubHistory(levels: [3: MapFixture.days(["2026-06-10"])])
        let model = MapModel(history: stub, zones: nil, sleep: { _ in throw CancellationError() })
        await model.load()
        let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
        driver.refresh(model, wantsBounds: true)
        await settle(driver, model)
        let first = try #require(driver.firstFitBounds(model))
        #expect(fits(driver, model, insets: false) == nil, "the controls are not measured yet")

        // The rules are withdrawn. The insets may arrive before the driver has seen it, or after.
        await stub.setRulesFailing(true)
        await model.reload()
        #expect(!model.rulesConfirmed)
        #expect(fits(driver, model, insets: true) == nil)
        driver.refresh(model, wantsBounds: true)
        #expect(driver.fitBounds == nil, "the bounds go with the drawing")
        await settle(driver, model)
        #expect(fits(driver, model, insets: true) == nil)

        // Back under a zone over the line's western end: one fit, of what is drawn now.
        let zone = ZoneCircle(centre: MapFixture.coordinate(-1000, 0), radiusMetres: 500)
        await stub.setCircles([zone])
        await stub.setRulesFailing(false)
        await model.reload()
        #expect(fits(driver, model, insets: true) == nil, "nothing is drawn yet")
        driver.refresh(model, wantsBounds: true)
        await settle(driver, model)
        let restored = try #require(fits(driver, model, insets: true))
        #expect(MKMapRectEqualToRect(restored, driver.currentContent.visibleBounds))
        #expect(restored.minX > first.minX, "the part under the zone is not framed")
        driver.stop()
    }

    @Test func aDeletedDayIsNotFramedByTheWaitingFit() async throws {
        let stub = MapStubHistory(levels: [3: MapFixture.days(["2026-06-10", "2026-06-11"], spacing: 5_000)])
        let model = MapModel(history: stub, zones: nil)
        await model.load()
        let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
        driver.refresh(model, wantsBounds: true)
        await settle(driver, model)
        let both = try #require(driver.firstFitBounds(model))

        await stub.deleteDay(MapFixture.day("2026-06-11"))
        await model.loadDayDeletions()
        #expect(fits(driver, model, insets: true) == nil)
        driver.refresh(model, wantsBounds: true)
        #expect(fits(driver, model, insets: true) == nil)
        await settle(driver, model)
        let left = try #require(fits(driver, model, insets: true))
        #expect(left.height < both.height / 2)
        driver.stop()
    }

    @Test func aRefreshThatWithdrawsNothingKeepsTheWaitingFit() async throws {
        let model = MapModel(history: MapStubHistory(levels: [3: MapFixture.days(["2026-06-10"])]), zones: nil)
        await model.load()
        let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
        driver.refresh(model, wantsBounds: true)
        await settle(driver, model)
        let first = try #require(driver.firstFitBounds(model))
        model.contentRevision += 1
        driver.refresh(model, wantsBounds: true)
        let kept = try #require(fits(driver, model, insets: true))
        #expect(MKMapRectEqualToRect(kept, first))
        driver.stop()
    }
}

/// Local taps and the bounds without a zone leave out the edge across the antimeridian, as the drawing does.
@Suite struct SeamHitAndBoundsTests {
    private let day = LocalDay("2026-06-10")!

    private func track(_ longitudes: [Double], latitude: Double = 0) -> DayTrack {
        DayTrack(date: day, lines: [TrackLine(
            coordinates: longitudes.map { Coordinate(latitude: latitude, longitude: $0) }, source: .phone, meanSpeed: 5, visits: 1)])
    }

    private func hit(_ longitude: Double, _ track: DayTrack, latitude: Double = 0) -> Bool {
        MapHitTest.day(
            at: Coordinate(latitude: latitude, longitude: longitude), toleranceMetres: 50, in: [track], clipCircles: []) != nil
    }

    private func same(_ a: MKMapRect, _ b: MKMapRect) -> Bool {
        abs(a.minX - b.minX) < 1 && abs(a.maxX - b.maxX) < 1 && abs(a.minY - b.minY) < 1 && abs(a.maxY - b.maxY) < 1
    }

    @Test func aCrossingOfTwoPointsIsNeitherTappedNorFramed() {
        let crossing = track([179.99, -179.99])
        for longitude in [180, -180, 179.995, -179.995, 0, 90, -90] { #expect(!hit(longitude, crossing), "\(longitude)") }
        #expect(GlowOverlayContent(days: [crossing], clipCircles: [], revision: 1).visibleBounds.isNull)
        #expect(GlowOverlayContent.bounds(of: [crossing]).isNull)
    }

    @Test func aRouteAcrossTheWrapStaysTappableOnBothSidesOnly() {
        let route = track([179.98, 179.99, 179.9999, -179.9999, -179.99, -179.98])
        for longitude in [179.985, 179.995, -179.995, -179.985] { #expect(hit(longitude, route), "\(longitude)") }
        // Its last drawn vertex on either side is 11 m from the antimeridian, within reach from the other side too.
        for longitude in [180, -180, 179.99995, -179.99995] { #expect(hit(longitude, route), "\(longitude)") }
        for longitude in [0, 0.005, 90, -90, 179.97, -179.97] { #expect(!hit(longitude, route), "\(longitude)") }
    }

    @Test func aLineOnTheFarSideOfTheWorldIsNotUnderTheTap() {
        // The tap's opposite meridian lies between the ends of the line's one edge, which is drawn.
        let line = track([-10.01, -9.99], latitude: 40)
        #expect(!hit(170, line, latitude: 40))
        #expect(hit(-10, line, latitude: 40))
        #expect(!hit(180, track([-90, 0, 90])))
    }

    @Test func theBoundsWithoutAZoneAreThoseOfThePiecesDrawn() throws {
        // Two pieces, and a lone vertex past the wrap that draws nothing.
        let route = track([179.98, 179.99, -179.99, -179.98, 179.97])
        let far = ZoneCircle(centre: Coordinate(latitude: 40, longitude: 20), radiusMetres: 100)
        let zoned = GlowOverlayContent(days: [route], clipCircles: [far], revision: 1).visibleBounds
        #expect(!zoned.isNull)
        #expect(same(GlowOverlayContent(days: [route], clipCircles: [], revision: 1).visibleBounds, zoned))
        #expect(same(GlowOverlayContent.bounds(of: [route]), zoned))
        // One drawn piece on the west side only: the world is not framed for its lone vertex on the east side.
        let oneSide = track([179.98, 179.99, -179.99])
        let bounds = GlowOverlayContent.bounds(of: [oneSide])
        #expect(!bounds.isNull && bounds.width < MKMapRect.world.width / 1_000)
        #expect(same(GlowOverlayContent(days: [oneSide], clipCircles: [], revision: 1).visibleBounds, bounds))
        // A route that is wide without crossing keeps all of its box.
        let wide = track([-120, 0, 120])
        #expect(GlowOverlayContent.bounds(of: [wide]).width > MKMapRect.world.width * 0.6)
    }
}

/// A fit from some of the visible tile segments would leave drawn routes out, so past the limit there is no answer.
@MainActor
@Suite struct TileBoundsLimitTests {
    private let key = RouteTileKey(z: 10, x: 512, y: 340)!
    private var box: MKMapRect { RouteTileGeometry.mapRect(key).insetBy(dx: 100, dy: 100) }

    @Test func pastTheLimitThereIsNoAnswerWhateverTheOrder() throws {
        let segments = [
            RouteTileSegment(x1: 200, y1: 200, x2: 210, y2: 210), RouteTileSegment(x1: 20, y1: 250, x2: 40, y2: 250),
            RouteTileSegment(x1: 300, y1: 20, x2: 300, y2: 40), RouteTileSegment(x1: 480, y1: 490, x2: 500, y2: 500)
        ]
        func bounds(_ segments: [RouteTileSegment], limit: Int) -> MKMapRect? {
            let tile = RouteTile(key: key, segments: RouteTileSegment.bytes(segments))
            return MapOverlayDriver.visibleTileBounds(
                in: box, clipCircles: [], tiles: { $0 == key ? tile : nil }, segmentLimit: limit)
        }
        let whole = try #require(bounds(segments, limit: 5))
        for order in [segments, segments.reversed()] {
            #expect(MKMapRectEqualToRect(try #require(bounds(order, limit: 5)), whole))
            #expect(MKMapRectEqualToRect(try #require(bounds(order, limit: 4)), whole))
            #expect(bounds(order, limit: 3) == nil)
        }
    }

    @Test func theFitTakesTheHubsBoxWhenTheTilesHoldTooMany() async throws {
        let corner = MKMapPoint(x: box.minX, y: box.minY).coordinate, far = MKMapPoint(x: box.maxX, y: box.maxY).coordinate
        let middle = MKMapPoint(x: box.midX, y: box.midY).coordinate
        let summary = RouteTileSummary(
            revision: "r1", days: [], vertices: MapTileMode.minimumVertices,
            bounds: .init(west: corner.longitude, south: far.latitude, east: far.longitude, north: corner.latitude),
            points: MapTileMode.minimumPoints)
        let zone = ZoneCircle(centre: Coordinate(latitude: middle.latitude, longitude: middle.longitude), radiusMetres: 500)
        func fit(segments count: Int) async -> MKMapRect {
            let one = RouteTileSegment.bytes([RouteTileSegment(x1: 20, y1: 30, x2: 40, y2: 30)])
            var data = Data(capacity: one.count * count)
            for _ in 0..<count { data.append(one) }
            let model = MapModel(
                history: MapStubHistory(levels: [:], circles: [zone]), zones: nil,
                tiles: StubTiles(
                    RouteTileRefresh(tilesAllowed: true, pending: [], hasCache: true, summary: summary),
                    tiles: [RouteTile(key: key, segments: data)]))
            await model.load()
            return MapOverlayDriver(model: model, renderer: GlowRenderCore()).tileModeBounds(model)
        }
        let few = await fit(segments: 10), many = await fit(segments: 400_001)
        #expect(few.width < box.width / 4, "the visible segments are framed")
        #expect(abs(many.width - box.width) < 10 && abs(many.height - box.height) < 10, "the hub's box is framed")
    }
}
#endif
