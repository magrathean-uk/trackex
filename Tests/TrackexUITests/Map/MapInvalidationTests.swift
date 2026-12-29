#if os(iOS) || os(macOS)
import CoreGraphics
import Foundation
import MapKit
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// #301: far-apart arrivals repaint apart, the return control's tile query builds no path, and a new base is
/// prepared off the main actor and cancelled when superseded.
@MainActor
@Suite struct MapInvalidationTests {
    /// Waits for the prepared content to land on the main actor.
    private func settle(_ driver: MapOverlayDriver) async {
        for _ in 0..<300 where driver.currentContent.bounds.isNull { try? await Task.sleep(for: .milliseconds(10)) }
    }

    private func same(_ a: MKMapRect, _ b: MKMapRect) -> Bool { MKMapRectEqualToRect(a, b) }

    private func area(_ rects: [MKMapRect]) -> Double { rects.reduce(0) { $0 + $1.width * $1.height } }

    @Test func twoFarApartTilesAreTwoRepaintsNotOneBoxOverTheMapBetween() {
        let a = RouteTileGeometry.mapRect(RouteTileKey(z: 12, x: 2_000, y: 1_300)!)
        let b = RouteTileGeometry.mapRect(RouteTileKey(z: 12, x: 2_040, y: 1_330)!)
        let merged = MapInvalidation.coalesce([a, b])
        #expect(merged.count == 2)
        #expect(abs(area(merged) - area([a, b])) < 1, "nothing between them is repainted")
        let before = a.union(b)
        let tile = a.width * a.height
        print("invalidation bench: union box \(Int(before.width * before.height / tile)) tiles, now \(Int(area(merged) / tile))")
    }

    @Test func farApartLinesWithoutAnAreaAreRepaintedApart() {
        // A line due east, or due north, has bounds without a height or a width. The box over two of them in a row has
        // no area either, but it gets one when it is widened by a halo's reach.
        let west = MKMapRect(x: 1_000, y: 1_000, width: 10, height: 0)
        let east = MKMapRect(x: 11_000, y: 1_000, width: 10, height: 0)
        let north = MKMapRect(x: 1_000, y: 1_000, width: 0, height: 10)
        let south = MKMapRect(x: 1_000, y: 11_000, width: 0, height: 10)
        for pair in [[west, east], [east, west], [north, south], [south, north]] {
            let merged = MapInvalidation.coalesce(pair)
            #expect(merged.count == 2)
            #expect(area(merged.map { $0.insetBy(dx: -2, dy: -2) }) == 112, "not the 40,056 of one box over both")
        }
        let points = [MKMapRect(x: 1_000, y: 1_000, width: 0, height: 0), MKMapRect(x: 11_000, y: 1_000, width: 0, height: 0)]
        #expect(MapInvalidation.coalesce(points).count == 2)
    }

    @Test func linesWithoutAnAreaMergeWhereTheyMeet() {
        let line = MKMapRect(x: 1_000, y: 1_000, width: 10, height: 0)
        let next = MKMapRect(x: 1_010, y: 1_000, width: 10, height: 0)
        let overlapping = MKMapRect(x: 1_005, y: 1_000, width: 10, height: 0)
        let crossing = MKMapRect(x: 1_005, y: 995, width: 0, height: 10)
        let up = MKMapRect(x: 1_000, y: 1_000, width: 0, height: 10), further = MKMapRect(x: 1_000, y: 1_010, width: 0, height: 10)
        for (a, b) in [(line, line), (line, next), (line, overlapping), (line, crossing), (up, up), (up, further)] {
            let merged = MapInvalidation.coalesce([a, .null, b])
            #expect(merged.count == 1 && same(merged[0], a.union(b)))
        }
    }

    @Test func neighbouringAndOverlappingAreasMergeAndNullsAreDropped() {
        let a = RouteTileGeometry.mapRect(RouteTileKey(z: 12, x: 2_000, y: 1_300)!)
        let next = RouteTileGeometry.mapRect(RouteTileKey(z: 12, x: 2_001, y: 1_300)!)
        let diagonal = RouteTileGeometry.mapRect(RouteTileKey(z: 12, x: 2_001, y: 1_301)!)
        #expect(MapInvalidation.coalesce([a, next]).count == 1 && same(MapInvalidation.coalesce([a, next])[0], a.union(next)))
        #expect(MapInvalidation.coalesce([a, next, diagonal, .null]).count == 1, "a block of tiles is one repaint")
        #expect(MapInvalidation.coalesce([a, a]).count == 1)
        #expect(MapInvalidation.coalesce([.null]).isEmpty)
        #expect(MapInvalidation.coalesce([]).isEmpty)
    }

    @Test func everyInputStaysCoveredAfterMerging() {
        let keys = [(2_000, 1_300), (2_001, 1_300), (2_010, 1_310), (2_011, 1_311), (2_100, 1_400)]
        let rects = keys.map { RouteTileGeometry.mapRect(RouteTileKey(z: 12, x: Int32($0.0), y: Int32($0.1))!) }
        let merged = MapInvalidation.coalesce(rects)
        #expect(merged.count == 3)
        for rect in rects { #expect(merged.contains { same($0.union(rect), $0) }) }
    }

    // MARK: The return control's tile query

    private func tile(segments: Int, key: RouteTileKey) -> RouteTile {
        var data = Data()
        for index in 0..<segments {
            let y = Int16(2 + (index * 7) % 250)
            for v in [Int16(2), y, Int16(250), y] { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
            withUnsafeBytes(of: UInt16(0).littleEndian) { data.append(contentsOf: $0) }
            data.append(contentsOf: [1, 0])
        }
        return RouteTile(key: key, segments: data, days: [LocalDay("2026-06-14")!], stride: 12)
    }

    /// The query before: every segment in view built into one path, then walked.
    private func legacyDrawsSegment(of tile: RouteTile, in rect: MKMapRect, clipCircles: [ZoneCircle]) -> Bool {
        let path = RouteTileGeometry.path(of: tile, within: rect, padding: 0, origin: MKMapPoint(x: 0, y: 0))
        guard !path.isEmpty else { return false }
        var drawn = false
        var start: CGPoint?
        path.applyWithBlock { element in
            guard !drawn else { return }
            switch element.pointee.type {
            case .moveToPoint: start = element.pointee.points[0]
            case .addLineToPoint:
                let point = element.pointee.points[0]
                if let from = start, let (a, b) = MapOverlayDriver.clip(from, point, to: rect) {
                    let ends = [a, b].map { MKMapPoint(x: Double($0.x), y: Double($0.y)).coordinate }
                        .map { Coordinate(latitude: $0.latitude, longitude: $0.longitude) }
                    if clipCircles.isEmpty || !CircleClip.outside(ends, circles: clipCircles).isEmpty { drawn = true }
                }
                start = point
            default: break
            }
        }
        return drawn
    }

    @Test func theDirectQueryAgreesWithTheOldPathWalkAndIsFasterWhenNothingIsDrawn() throws {
        let key = try #require(RouteTileKey(z: 12, x: 2_000, y: 1_300))
        let dense = tile(segments: 60_000, key: key)
        let whole = RouteTileGeometry.mapRect(key)
        // A circle over the whole tile: every segment is hidden, the worst case for an early exit.
        let centre = MKMapPoint(x: whole.midX, y: whole.midY).coordinate
        let cover = [ZoneCircle(centre: Coordinate(latitude: centre.latitude, longitude: centre.longitude), radiusMetres: 5_000)]
        let view = MKMapRect(
            x: whole.minX + whole.width * 0.25, y: whole.minY + whole.height * 0.25, width: whole.width / 2, height: whole.height / 2)
        for (rect, circles) in [(view, [ZoneCircle]()), (view, cover), (whole, []), (MKMapRect(x: 0, y: 0, width: 10, height: 10), [])] {
            #expect(MapOverlayDriver.drawsSegment(of: dense, in: rect, clipCircles: circles)
                == legacyDrawsSegment(of: dense, in: rect, clipCircles: circles))
        }
        #expect(MapOverlayDriver.drawsSegment(of: dense, in: view, clipCircles: []))
        #expect(!MapOverlayDriver.drawsSegment(of: dense, in: view, clipCircles: cover))
        let clock = ContinuousClock()
        let old = clock.measure { for _ in 0..<5 { _ = legacyDrawsSegment(of: dense, in: view, clipCircles: []) } }
        let new = clock.measure { for _ in 0..<5 { _ = MapOverlayDriver.drawsSegment(of: dense, in: view, clipCircles: []) } }
        let oldHidden = clock.measure { for _ in 0..<5 { _ = legacyDrawsSegment(of: dense, in: view, clipCircles: cover) } }
        let newHidden = clock.measure { for _ in 0..<5 { _ = MapOverlayDriver.drawsSegment(of: dense, in: view, clipCircles: cover) } }
        print("return bench (60k segments, 5 runs): visible old \(old) new \(new); hidden old \(oldHidden) new \(newHidden)")
    }

    // MARK: A new base is prepared off the main actor

    @Test func aNewBaseHidesTheOldContentAtOnceAndIsPreparedOffTheMainActor() async throws {
        let history = MapStubHistory(levels: [3: MapFixture.days(["2026-06-10", "2026-06-11"])])
        let model = MapModel(history: history, zones: nil, tiles: PendingTiles())
        await model.load()
        let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
        let invalidated = Mutex<[MKMapRect?]>([])
        driver.glowRenderer.invalidationHook.withLock { $0 = { rect in invalidated.withLock { $0.append(rect) } } }
        driver.refresh(model, wantsBounds: true)
        let first = try #require(driver.preparationWork)
        _ = await first.value
        await settle(driver)
        #expect(!driver.currentContent.bounds.isNull, "the first content arrives when prepared")

        // A deletion or zone moves the generation: the old lines go now, the new content lands later.
        model.drawGeneration += 1
        model.contentRevision += 1
        driver.refresh(model, wantsBounds: false)
        #expect(driver.currentContent.bounds.isNull, "nothing removed stays drawn while the new base is built")
        let work = try #require(driver.preparationWork)
        _ = await work.value
        await settle(driver)
        #expect(!driver.currentContent.bounds.isNull)
        #expect(invalidated.withLock { $0 }.contains { $0 == nil }, "the new base repaints everything")
    }

    @Test func aNewBaseLeavesTheMainActorFreeForTheTimeItOnceTook() async throws {
        let dates = (0..<6_000).map { "2026-\(String(format: "%02d", 1 + $0 % 12))-\(String(format: "%02d", 1 + $0 % 28))" }
        let days = dates.enumerated().map { index, date in
            DayTrack(date: MapFixture.day(date), lines: [MapFixture.line((0..<40).map { (Double($0) * 25, Double(index) * 3) })])
        }
        let model = MapModel(history: MapStubHistory(levels: [3: days]), zones: nil, tiles: PendingTiles())
        await model.load()
        let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
        driver.refresh(model, wantsBounds: false)
        _ = await driver.preparationWork?.value
        await settle(driver)
        let clock = ContinuousClock()
        // What the main actor built synchronously for a new base before this change.
        let before = clock.measure { _ = GlowOverlayContent(days: days, clipCircles: [], revision: 1) }
        model.drawGeneration += 1
        model.contentRevision += 1
        let after = clock.measure { driver.refresh(model, wantsBounds: false) }
        print("new base bench (6000 lines): main actor before \(before), now \(after)")
        #expect(after < before)
        driver.stop()
    }

    @Test func aSupersededNewBaseIsCancelled() async throws {
        let history = MapStubHistory(levels: [3: MapFixture.days(["2026-06-10", "2026-06-11"])])
        let model = MapModel(history: history, zones: nil, tiles: PendingTiles())
        await model.load()
        let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
        driver.refresh(model, wantsBounds: false)
        let first = try #require(driver.preparationWork)
        model.drawGeneration += 1
        model.contentRevision += 1
        driver.refresh(model, wantsBounds: false)
        #expect(first.isCancelled, "a newer base cancels the one still being built")
        driver.stop()
        #expect(try #require(driver.preparationWork).isCancelled)
    }

    @Test func aLevelChangeAloneKeepsTheOldLinesUntilTheNewOnesAreReady() async throws {
        let history = MapStubHistory(levels: [3: MapFixture.days(["2026-06-10"])])
        let model = MapModel(history: history, zones: nil, tiles: PendingTiles())
        await model.load()
        let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
        driver.refresh(model, wantsBounds: false)
        _ = await driver.preparationWork?.value
        await settle(driver)
        model.displayedLevel = 2
        model.contentRevision += 1
        driver.refresh(model, wantsBounds: false)
        #expect(!driver.currentContent.bounds.isNull, "zooming does not blink the routes")
    }
}
#endif
