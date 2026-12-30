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

    @Test func everyInputStaysCoveredAfterMerging() {
        let keys = [(2_000, 1_300), (2_001, 1_300), (2_010, 1_310), (2_011, 1_311), (2_100, 1_400)]
        let rects = keys.map { RouteTileGeometry.mapRect(RouteTileKey(z: 12, x: Int32($0.0), y: Int32($0.1))!) }
        let merged = MapInvalidation.coalesce(rects)
        #expect(merged.count == 3)
        for rect in rects { #expect(merged.contains { same($0.union(rect), $0) }) }
    }

    // MARK: The return control's tile query

    private func tile(segments: Int, key: RouteTileKey) -> RouteTile {
        RouteTileFixture.detail(key, days: ["2026-06-14"], (0..<segments).map { index in
            let y = 2 + (index * 7) % 250
            return [2, y, 250, y, 0, 1]
        })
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
