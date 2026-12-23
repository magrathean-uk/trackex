#if os(iOS) || os(macOS)
import CoreGraphics
import Foundation
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// #299: today's local copy over its hub copy is one ink, and a stand-in ancestor's budget share is what it draws.
@MainActor
@Suite struct TileInkTests {
    /// A payload v2 tile: each segment `[x1, y1, x2, y2, day index, band]`, with its visits at the end when more
    /// than one.
    private func detail(_ key: RouteTileKey, days: [String], _ segments: [[Int]]) -> RouteTile {
        var data = Data()
        for s in segments {
            for v in s[0..<4] { withUnsafeBytes(of: Int16(v).littleEndian) { data.append(contentsOf: $0) } }
            withUnsafeBytes(of: UInt16(s[4]).littleEndian) { data.append(contentsOf: $0) }
            data.append(contentsOf: [UInt8(s[5]), s.count > 6 ? UInt8(s[6]) : 1])
        }
        return RouteTile(key: key, segments: data, days: days.compactMap(LocalDay.init), stride: 12)
    }

    private let key = RouteTileKey(z: 12, x: 2_000, y: 1_300)!

    @Test func aHiddenDaysSegmentsAreLeftOutOfTheTilesStrokes() {
        let tile = detail(key, days: ["2026-06-13", "2026-06-14"], [
            [10, 10, 200, 10, 0, 255], [10, 40, 200, 40, 1, 255], [10, 70, 200, 70, 1, 255]
        ])
        let whole = RouteTileGeometry.mapRect(key)
        let origin = MKMapPoint(x: whole.minX, y: whole.minY)
        func segments(hiding: Set<LocalDay>) -> Int {
            var budget = Int.max
            let paths = RouteTileGeometry.paths(of: tile, within: whole, origin: origin, byBand: true, budget: &budget, hiding: hiding)
            return Int.max - budget + (paths.isEmpty ? 0 : 0)
        }
        #expect(segments(hiding: []) == 3)
        #expect(segments(hiding: [LocalDay("2026-06-14")!]) == 1, "the hub's copy of the locally drawn day is not drawn")
        #expect(RouteTileGeometry.segmentCount(of: tile, within: whole, hiding: [LocalDay("2026-06-14")!]) == 1)
        #expect(RouteTileGeometry.segmentCount(of: tile, within: whole) == 3)
    }

    /// The hub lists a road once for all its days, under the newest: today's trip must not take the earlier visits away.
    @Test func earlierVisitsToARoadTravelledTodayStayDrawn() throws {
        let today = LocalDay("2026-06-14")!
        let tile = detail(key, days: ["2026-06-14", "2026-06-13"], [
            [10, 10, 200, 10, 0, 255, 11], [10, 40, 200, 40, 0, 255, 1], [10, 70, 200, 70, 0, 255, 4], [10, 90, 200, 90, 1, 255, 4]
        ])
        let whole = RouteTileGeometry.mapRect(key)
        func buckets(hiding: Set<LocalDay>) -> [Int] {
            var budget = Int.max
            return RouteTileGeometry.paths(
                of: tile, within: whole, origin: MKMapPoint(x: whole.minX, y: whole.minY), byBand: true, budget: &budget,
                hiding: hiding).keys.map(\.bucket).sorted()
        }
        #expect(buckets(hiding: []) == [0, 2, 3])
        // Ten earlier visits keep the brightest bucket, three of the four drop one, the lone visit of today goes and
        // the road today did not touch keeps its four.
        #expect(buckets(hiding: [today]) == [1, 2, 3])
        #expect((0..<4).map { RouteTileGeometry.drawnVisits(of: tile, $0, hiding: [today]) } == [10, nil, 3, 4])
        #expect(RouteTileGeometry.segmentCount(of: tile, within: whole, hiding: [today]) == 3)
    }

    @Test func onlyTodaysLoadedLinesHideTheirHubCopyNeverPendingDays() async {
        let history = bigHistory(days: 30, vertices: 1_000)
        let today = history[3].date
        let pendingDay = LocalDay("2025-06-01")!
        let pending = [DayTrack(date: pendingDay, lines: [MapFixture.line([(0, 0), (100, 100)])])]
        let stub = MapStubHistory(levels: [MapSimplification.coarsest: history])
        let model = MapModel(history: stub, zones: nil, tiles: StubTiles(RouteTileRefresh(tilesAllowed: true, pending: pending)))
        await model.load()
        #expect(model.drawsFromTiles)
        #expect(model.hubCopiesHidden(today: today) == [today])
        #expect(!model.hubCopiesHidden(today: today).contains(pendingDay), "a pending day's uploaded part exists only in the tiles")
        #expect(model.hubCopiesHidden(today: nil).isEmpty)
        let small = MapModel(
            history: MapStubHistory(levels: [MapSimplification.coarsest: bigHistory(days: 3, vertices: 100)]), zones: nil,
            tiles: StubTiles(RouteTileRefresh(tilesAllowed: true, pending: [])))
        await small.load()
        #expect(small.hubCopiesHidden(today: today).isEmpty, "nothing is doubled when the glow overlay draws everything")
    }

    @Test func aStandInAncestorsShareCountsOnlyTheSegmentsInItsFootprint() {
        // One z12 tile with a segment in each quarter, drawn at z13 under two of its children.
        let parent = key
        let tile = detail(parent, days: ["2026-06-14"], [
            [50, 50, 100, 60, 0, 255], [400, 50, 450, 60, 0, 255], [50, 400, 100, 450, 0, 255], [400, 400, 450, 450, 0, 255]
        ])
        let child = parent.children[0]
        let within = RouteTileGeometry.mapRect(child)
        #expect(tile.segmentCount == 4)
        #expect(RouteTileGeometry.segmentCount(of: tile, within: within) == 1, "one quarter holds one segment")
        let shares = RouteTileGeometry.shares(counts: [RouteTileGeometry.segmentCount(of: tile, within: within), 119_999], budget: 120_000)
        #expect(shares == [1, 119_999], "the budget is not spent on segments that are not drawn")
    }
}

/// #296: a summary box that a zone only partly covers is fitted from the visible tile segments.
@MainActor
@Suite struct SummaryBoxFitTests {
    private func point(_ latitude: Double, _ longitude: Double) -> MKMapPoint {
        MKMapPoint(CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
    }

    /// One east-west segment through the middle of a tile.
    private func tile(_ key: RouteTileKey) -> RouteTile {
        RouteTile(key: key, segments: RouteTileSegment.bytes([RouteTileSegment(x1: 100, y1: 256, x2: 400, y2: 256)]))
    }

    private var box: MKMapRect {
        let nw = point(51.5, -0.5), se = point(50.5, 0.5)
        return MKMapRect(x: nw.x, y: nw.y, width: se.x - nw.x, height: se.y - nw.y)
    }

    private func cache(_ keys: [RouteTileKey]) -> [RouteTileKey: RouteTile] {
        Dictionary(uniqueKeysWithValues: keys.map { ($0, tile($0)) })
    }

    @Test func aZoneOverTheWestOfTheBoxKeepsTheHiddenPartOutOfTheFrame() throws {
        // Two drawn segments: one in the westmost tile, one in the eastmost; every other tile is empty.
        let keys = RouteTileGeometry.coveringKeys(in: box, zoom: 10)
        let west = try #require(keys.min { $0.x < $1.x }), east = try #require(keys.max { $0.x < $1.x })
        var tiles = Dictionary(uniqueKeysWithValues: keys.map { ($0, RouteTile(key: $0, segments: Data())) })
        tiles[west] = tile(west)
        tiles[east] = tile(east)
        // A zone over the whole of the western segment, which does not reach the eastern one.
        let span = RouteTileGeometry.tileSpan(zoom: 10)
        let middle = MKMapPoint(x: Double(west.x) * span + span * 250 / 512, y: Double(west.y) * span + span / 2)
        let zone = ZoneCircle(
            centre: Coordinate(latitude: middle.coordinate.latitude, longitude: middle.coordinate.longitude),
            radiusMetres: 10_000)
        #expect(MapOverlayDriver.zoneReaches(box, masks: DayRouteFraming.masks(for: [zone])), "the zone overlaps the box")
        let open = try #require(MapOverlayDriver.visibleTileBounds(in: box, clipCircles: [], tiles: { tiles[$0] }))
        let framed = try #require(MapOverlayDriver.visibleTileBounds(in: box, clipCircles: [zone], tiles: { tiles[$0] }))
        #expect(open.minX < framed.minX, "the hidden segment no longer pulls the camera west")
        #expect(framed.minX >= RouteTileGeometry.mapRect(east).minX, "only the eastern segment is framed")
        #expect(framed.maxX == open.maxX)
    }

    /// F-047: the box is kept between the tiles that arrive, and worked out again when a covering tile or a zone changes.
    @Test func theVisibleBoxIsKeptUntilACoveringTileOrAZoneChanges() throws {
        let keys = RouteTileGeometry.coveringKeys(in: box, zoom: 10)
        let source = StubTiles(.none, tiles: keys.map { tile($0) })
        let driver = MapOverlayDriver(
            model: MapModel(history: MapStubHistory(levels: [:]), zones: nil, tiles: source), renderer: GlowRenderCore())
        let zone = ZoneCircle(centre: Coordinate(latitude: 51, longitude: 0), radiusMetres: 500)
        func bounds(_ circles: [ZoneCircle]) -> MKMapRect? { driver.visibleTileBounds(in: box, clipCircles: circles, tiles: source) }
        let whole = try #require(bounds([zone]))
        // A marked answer shows whether the next one was kept or worked out again.
        let mark = MKMapRect(x: 1, y: 2, width: 3, height: 4)
        driver.tileBounds?.visible = mark
        let kept = try #require(bounds([zone]))
        #expect(MKMapRectEqualToRect(kept, mark))
        let unzoned = try #require(bounds([]))
        #expect(!MKMapRectEqualToRect(unzoned, mark), "the zones changed")

        let east = try #require(keys.max { $0.x < $1.x })
        for key in keys where key.x == east.x {
            source.tiles.withLock { $0[key] = RouteTile(key: key, segments: Data()) }
        }
        let shrunk = try #require(bounds([zone]))
        #expect(shrunk.maxX < whole.maxX, "a covering tile changed")
        source.tiles.withLock { $0[east] = nil }
        #expect(bounds([zone]) == nil)
        #expect(driver.tileBounds == nil)
    }

    @Test func aZoneAwayFromTheBoxChangesNothingAndMissingTilesGiveNoAnswer() throws {
        let keys = RouteTileGeometry.coveringKeys(in: box, zoom: 10)
        let tiles = cache(keys)
        let far = ZoneCircle(centre: Coordinate(latitude: 10, longitude: 100), radiusMetres: 500)
        #expect(!MapOverlayDriver.zoneReaches(box, masks: DayRouteFraming.masks(for: [far])))
        let missing = Array(tiles.keys.dropFirst())
        let partial = cache(missing)
        #expect(MapOverlayDriver.visibleTileBounds(in: box, clipCircles: [far], tiles: { partial[$0] }) == nil,
                "a frame from some of the tiles would be too small")
        #expect(MapOverlayDriver.visibleTileBounds(in: box, clipCircles: [far], tiles: { _ in nil }) == nil)
    }
}
#endif
