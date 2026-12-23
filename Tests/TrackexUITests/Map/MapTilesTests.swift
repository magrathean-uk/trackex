import CoreGraphics
import Foundation
import MapKit
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// A tile source with a fixed refresh answer and tiles in memory.
final class StubTiles: RouteTileProviding, @unchecked Sendable {
    let answer: Mutex<RouteTileRefresh>
    let tiles: Mutex<[RouteTileKey: RouteTile]>
    let trims = Mutex(0)
    /// What `checkDeletions` answers (false: a deletion was made since the last refresh).
    let deletionsAllow = Mutex(true)
    let notedDays = Mutex<[Set<LocalDay>]>([])

    init(_ answer: RouteTileRefresh, tiles: [RouteTile] = []) {
        self.answer = Mutex(answer)
        self.tiles = Mutex(Dictionary(uniqueKeysWithValues: tiles.map { ($0.key, $0) }))
    }

    func cachedTile(_ key: RouteTileKey) -> RouteTile? { tiles.withLock { $0[key] } }
    func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] { [] }
    /// As `RouteTileStore.refresh`: an unconfirmed deletion (`deletionsAllow` false) refuses tiles.
    func refresh() async -> RouteTileRefresh {
        var refresh = answer.withLock { $0 }
        if !deletionsAllow.withLock({ $0 }) { refresh.tilesAllowed = false }
        return refresh
    }
    func trimMemory() { trims.withLock { $0 += 1 } }
    func checkDeletions() async -> Bool { deletionsAllow.withLock { $0 } }
    func noteHubDays(_ days: Set<LocalDay>) async { notedDays.withLock { $0.append(days) } }
    /// One slot, as `RouteTileStore`: a later registration replaces the earlier one.
    let observer = Mutex<(@Sendable (RouteTileRecoveryHold) -> Void)?>(nil)
    func observeRecoveryHolds(_ observer: @escaping @Sendable (RouteTileRecoveryHold) -> Void) {
        self.observer.withLock { $0 = observer }
    }
    /// What the store does when a tile request finds a recovery hold.
    func reportHold(_ reason: RouteTileRecoveryHold) { observer.withLock { $0 }?(reason) }
}

/// One long line per day, `vertices` vertices each.
func bigHistory(days: Int, vertices: Int) -> [DayTrack] {
    (0..<days).map { index in
        let date = LocalDay(year: 2025, month: 1 + index / 28, day: 1 + index % 28)!
        let metres = (0..<vertices).map { (Double($0) * 10, Double(index) * 50) }
        return DayTrack(date: date, lines: [MapFixture.line(metres)])
    }
}

private func tile(_ key: RouteTileKey, _ segments: [[Int16]]) -> RouteTile {
    RouteTile(key: key, segments: RouteTileSegment.bytes(segments.map { RouteTileSegment(x1: $0[0], y1: $0[1], x2: $0[2], y2: $0[3]) }))
}

/// A payload v2 tile: each segment `[x1, y1, x2, y2, day index, band]` (band 255 none).
private func detailTile(_ key: RouteTileKey, days: [String], _ segments: [[Int]]) -> RouteTile {
    var data = Data()
    for s in segments {
        for v in s[0..<4] { withUnsafeBytes(of: Int16(v).littleEndian) { data.append(contentsOf: $0) } }
        withUnsafeBytes(of: UInt16(s[4]).littleEndian) { data.append(contentsOf: $0) }
        data.append(contentsOf: [UInt8(s[5]), 0])
    }
    return RouteTile(key: key, segments: data, days: days.compactMap(LocalDay.init), stride: 12)
}

/// The world pixel of `coordinate` at zoom `z` (Web Mercator, 512-pixel tiles).
private func worldPixel(_ coordinate: Coordinate, z: Int32) -> (x: Double, y: Double) {
    let size = Double(Int64(1) << z) * 512
    let radians = coordinate.latitude * .pi / 180
    return ((coordinate.longitude + 180) / 360 * size, (1 - log(tan(radians) + 1 / cos(radians)) / .pi) / 2 * size)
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

    @Test func mapDateUsesGregorianComponentsInTheDeviceTimeZone() throws {
        var calendar = Calendar(identifier: .buddhist)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: -3600))
        let now = Date(timeIntervalSince1970: 0)
        #expect(MapTileMode.today(now: now, calendar: calendar) == LocalDay("1969-12-31"))
    }

    @Test func aLargeAllTimeHistoryDrawsFromTilesWithTodayAndPendingOnTop() async {
        let history = bigHistory(days: 30, vertices: 1_000)
        let today = history[3].date
        let (model, _) = await model(history: history, answer: RouteTileRefresh(tilesAllowed: true, pending: pending))
        #expect(model.drawsFromTiles)
        let drawn = model.locallyDrawnDays(today: today)
        #expect(drawn.map(\.date) == [today, pendingDay])
        // Tap-to-day finds what the glow overlay draws itself (pending days) before the tiles.
        let hit = model.open(at: MapFixture.coordinate(50, 50), toleranceMetres: 20)
        #expect(hit == pendingDay)
    }

    @Test func aSmallHistoryIsDrawnLocally() async {
        let (small, _) = await model(history: bigHistory(days: 3, vertices: 100), answer: .init(tilesAllowed: true, pending: []))
        #expect(!small.drawsFromTiles)
        #expect(small.locallyDrawnDays(today: nil).count == 3)

        // Tiles carry speed bands (payload v2), so the speed-coloured map (build 13) draws from them.
        let (large, _) = await model(history: bigHistory(days: 30, vertices: 1_000), answer: .init(tilesAllowed: true, pending: []))
        #expect(large.drawsFromTiles)
    }

    @Test func offlineWithNothingCachedTheSavedHistoryIsDrawnLocallyWithPendingPoints() async {
        let history = bigHistory(days: 30, vertices: 1_000)
        let (model, _) = await model(
            history: history, answer: RouteTileRefresh(tilesAllowed: true, pending: pending), origin: .cache)
        #expect(model.isStale)
        #expect(!model.drawsFromTiles)
        #expect(model.locallyDrawnDays(today: nil).count == 31)

        // With tiles cached the map keeps drawing them while the hub cannot be reached.
        let (cached, _) = await self.model(
            history: history, answer: RouteTileRefresh(tilesAllowed: true, pending: pending, hasCache: true),
            origin: .cache)
        #expect(cached.isStale)
        #expect(cached.drawsFromTiles)
        #expect(cached.locallyDrawnDays(today: nil).map(\.date) == [pendingDay])
    }

    @Test func aTapOnATileSegmentOpensItsDayWithoutLoadedTracks() {
        // 1 m/pt: zoom 17 rounds to the hub's 16; a segment through the tap point and one 10 px away.
        let tap = Coordinate(latitude: 10, longitude: -30)
        let metresPerPoint = 1.0
        let zoom = RouteTileHitTest.zoom(metresPerPoint: metresPerPoint, latitude: tap.latitude)
        #expect(zoom == 16)
        let world = worldPixel(tap, z: zoom)
        let key = RouteTileKey(z: zoom, x: Int32(world.x / 512), y: Int32(world.y / 512))!
        let px = Int(world.x) - Int(key.x) * 512, py = Int(world.y) - Int(key.y) * 512
        let tolerance = metresPerPoint * RouteTileHitTest.tolerancePoints
        let days = ["2026-06-14", "2026-06-13"]
        let both = detailTile(key, days: days, [
            [px - 20, py, px + 20, py, 1, 2],
            [px - 20, py + 10, px + 20, py + 10, 0, 4]
        ])
        func hit(_ tile: RouteTile?, _ cache: [RouteTileKey: RouteTile]? = nil, clip: [ZoneCircle] = []) -> LocalDay? {
            let cache = cache ?? (tile.map { [key: $0] } ?? [:])
            return RouteTileHitTest.day(at: tap, toleranceMetres: tolerance, tiles: { cache[$0] }, clipCircles: clip)
        }
        #expect(hit(both) == LocalDay("2026-06-13"), "the nearest segment's day")
        // Equally near (within the tie slack): the newest day wins.
        let tied = detailTile(key, days: days, [[px - 20, py + 1, px + 20, py + 1, 0, 1], [px - 20, py, px + 20, py, 1, 1]])
        #expect(hit(tied) == LocalDay("2026-06-14"))
        // Nothing within the tolerance, a v1 tile, a tap inside a zone, or no tile: no day.
        #expect(hit(detailTile(key, days: days, [[px - 20, py + 60, px + 20, py + 60, 0, 1]])) == nil)
        #expect(hit(tile(key, [[Int16(px - 20), Int16(py), Int16(px + 20), Int16(py)]])) == nil)
        #expect(hit(both, clip: [ZoneCircle(centre: tap, radiusMetres: 50)]) == nil)
        #expect(hit(nil) == nil)
        // A missing tile is read from a cached parent, as drawn.
        let parent = key.ancestor(levels: 1)!
        let ppx = (Int(world.x) / 2) - Int(parent.x) * 512, ppy = (Int(world.y) / 2) - Int(parent.y) * 512
        let coarse = detailTile(parent, days: ["2026-06-12"], [[ppx - 10, ppy, ppx + 10, ppy, 0, 0]])
        #expect(hit(nil, [parent: coarse]) == LocalDay("2026-06-12"))
    }

    @Test func aTapOnASaturatedHomeTileReadsItsZoom12Ancestor() {
        // The home z13 cap: a tile at the hub's budget above z12 is drawn, and tapped, from its z12
        // ancestor (level 1, complete), never from the saturated tile.
        let tap = Coordinate(latitude: 10, longitude: -30)
        let zoom: Int32 = 14
        // 9.6 m per pixel at z14 on the equator, a little less at 10 degrees.
        let metresPerPoint = 2 * Double.pi * 6_378_137 * cos(10 * Double.pi / 180) / (512 * 16_384)
        #expect(RouteTileHitTest.zoom(metresPerPoint: metresPerPoint, latitude: 10) == zoom)
        let world = worldPixel(tap, z: zoom)
        let key = RouteTileKey(z: zoom, x: Int32(world.x / 512), y: Int32(world.y / 512))!
        let px = Int(world.x) - Int(key.x) * 512, py = Int(world.y) - Int(key.y) * 512
        var segments = Array(repeating: [px - 5, py, px + 5, py, 0, 1], count: RouteTilePayload.segmentBudget)
        segments[0] = [px - 5, py, px + 5, py, 0, 1]
        let saturated = detailTile(key, days: ["2026-06-14"], segments)
        #expect(saturated.isSaturated)
        let home = key.ancestor(levels: zoom - 12)!
        let scale = 4.0
        let hx = Int(world.x / scale) - Int(home.x) * 512, hy = Int(world.y / scale) - Int(home.y) * 512
        let complete = detailTile(home, days: ["2026-06-10"], [[hx - 3, hy, hx + 3, hy, 0, 2]])
        let cache = [key: saturated, home: complete]
        let day = RouteTileHitTest.day(
            at: tap, toleranceMetres: metresPerPoint * RouteTileHitTest.tolerancePoints, tiles: { cache[$0] },
            clipCircles: [])
        #expect(day == LocalDay("2026-06-10"))
        #expect(RouteTileGeometry.drawable([key], from: { cache[$0] }).map(\.key) == [home])
    }

    @Test func speedBandsDrawInTheBandColoursOfTheBinsSpeed() {
        // A bin's band is `TrackexRoute.band(for:)` of the bin's speed, the band every other route view uses.
        for bin in [0, 20, 39, 60, 80, 101, 120, 200, 254] {
            let speed = RouteTilePayload.speed(ofBin: bin)
            #expect(RouteTileGeometry.band(ofBin: bin) == TrackexRoute.band(for: speed)?.rawValue, "bin \(bin)")
        }
        #expect(RouteTileGeometry.band(ofBin: nil) == nil)
        #expect(RouteTileGeometry.colour(band: 0) == TrackexRoute.speedStops[0])
        #expect(RouteTileGeometry.colour(band: 4) == TrackexRoute.speedStops[4])
        #expect(RouteTileGeometry.colour(band: nil) == TrackexRoute.glow)
        let key = RouteTileKey(z: 10, x: 5, y: 7)!
        let rect = RouteTileGeometry.mapRect(key)
        // Speed bins 39 and 101 are 1.4 and 20 m/s: walk and drive (bands 0 and 3); 255 is no speed.
        let detail = detailTile(key, days: ["2026-06-14"], [
            [10, 10, 20, 20, 0, 39], [30, 30, 40, 40, 0, 39], [50, 50, 60, 60, 0, 101], [70, 70, 80, 80, 0, 255]
        ])
        func strokes(_ tile: RouteTile, byBand: Bool) -> [RouteTileStroke: [CGMutablePath]] {
            var budget = Int.max
            return RouteTileGeometry.paths(of: tile, within: rect, origin: rect.origin, byBand: byBand, budget: &budget)
        }
        #expect(Set(strokes(detail, byBand: true).keys.map(\.band)) == [0, 3, nil])
        #expect(Array(strokes(detail, byBand: false).keys) == [RouteTileStroke(band: nil, bucket: 0)])
        // A v1 tile has no bands: one glow path even on the speed map.
        let plain = tile(key, [[10, 10, 20, 20]])
        #expect(Array(strokes(plain, byBand: true).keys) == [RouteTileStroke(band: nil, bucket: 0)])
    }

    @Test func aDeletionTurnsTilesOffBeforeTheReloadWaitsOnTheHub() async {
        let history = bigHistory(days: 30, vertices: 1_000)
        let stub = MapStubHistory(levels: [MapSimplification.coarsest: history])
        let tiles = StubTiles(RouteTileRefresh(tilesAllowed: true, pending: []))
        let model = MapModel(history: stub, zones: nil, tiles: tiles)
        await model.load()
        #expect(model.drawsFromTiles)

        // A day is deleted on this phone; the reload's tracks read is slow to answer.
        tiles.deletionsAllow.withLock { $0 = false }
        tiles.answer.withLock { $0 = RouteTileRefresh(tilesAllowed: false, pending: []) }
        await stub.holdNextTracks()
        let reload = Task { await model.reload() }
        let deadline = Date().addingTimeInterval(5)
        while await !stub.isHolding, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(await stub.isHolding)
        #expect(!model.drawsFromTiles, "no draw reads tiles while the hub is asked")
        await stub.release()
        await reload.value
        #expect(!model.drawsFromTiles)
    }

    @Test func eachHubTracksReplyTellsTheTileSourceItsDays() async {
        let history = bigHistory(days: 3, vertices: 10)
        let (model, tiles) = await model(history: history, answer: RouteTileRefresh(tilesAllowed: true, pending: []))
        #expect(tiles.notedDays.withLock { $0.last } == Set(history.map(\.date)))
        _ = model
        // The saved copy says nothing about what the hub holds.
        let (_, offline) = await self.model(history: history, answer: .none, origin: .cache)
        #expect(offline.notedDays.withLock { $0.isEmpty })
    }

    @Test func aTapOnAV1TileFallsBackToTheLoadedTracks() async {
        let history = bigHistory(days: 30, vertices: 1_000)
        let (model, _) = await model(history: history, answer: RouteTileRefresh(tilesAllowed: true, pending: pending))
        #expect(model.drawsFromTiles)
        // No tile carries days (v1, or not loaded yet): the loaded line 100 m north is the third day.
        #expect(model.open(at: MapFixture.coordinate(500, 100), toleranceMetres: 20) == history[2].date)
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
        context.setStrokeColor(TrackexRoute.glow)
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

extension MapTilesTests {
    /// F-064: a reload keeps the tiles in memory: they are on screen and a tap reads them.
    @Test func aReloadKeepsTheTileMemory() async {
        let (model, tiles) = await model(
            history: bigHistory(days: 30, vertices: 1_000), answer: .init(tilesAllowed: true, pending: []))
        await model.reload()
        #expect(model.drawsFromTiles)
        #expect(tiles.trims.withLock { $0 } == 0)
    }

    /// F-064, F-083: the tile overlay is drawn again, which asks for the tiles in view, once after a trim and on a
    /// reload while a tile is missing.
    @Test func trimmedAndMissingTilesAreAskedForAgain() async throws {
        let (model, _) = await model(
            history: bigHistory(days: 30, vertices: 1_000), answer: .init(tilesAllowed: true, pending: []))
        let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
        driver.refresh(model, wantsBounds: false)
        let repaints = Mutex(0)
        try #require(driver.tileRenderer).invalidationHook.withLock { $0 = { _ in repaints.withLock { $0 += 1 } } }
        func repainted() -> Int {
            driver.refresh(model, wantsBounds: false)
            return repaints.withLock { $0 }
        }
        model.restoreTrimmedTiles()
        #expect(repainted() == 0, "nothing was trimmed")
        model.trimForBackground()
        model.restoreTrimmedTiles()
        #expect(repainted() == 1)
        model.restoreTrimmedTiles()
        #expect(repainted() == 1)

        await model.reload()
        #expect(repainted() == 1, "nothing changed and nothing is missing")
        model.noteTileCoverage(missing: true)
        await model.reload()
        #expect(repainted() == 2)
        driver.stop()
    }

    /// F-047: without a box from the hub, the first fit takes in the whole loaded history, worked out with the content.
    @Test func withoutTheHubsBoxTheFitTakesInTheLoadedHistory() async throws {
        let history = bigHistory(days: 30, vertices: 1_000)
        let (model, _) = await model(history: history, answer: .init(tilesAllowed: true, pending: []))
        #expect(model.drawsFromTiles && model.tileSummaryBounds == nil)
        let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
        let (applied, continuation) = AsyncStream<Void>.makeStream()
        driver.onApplied = { continuation.finish() }
        driver.refresh(model, wantsBounds: true)
        #expect(driver.routeBounds(model).isNull, "nothing is worked out on the main actor")
        for await _ in applied {}
        let whole = GlowOverlayContent.bounds(of: history)
        #expect(MKMapRectEqualToRect(try #require(driver.fitBounds), whole))
        #expect(MKMapRectEqualToRect(driver.routeBounds(model), whole))
        driver.stop()
    }
}
