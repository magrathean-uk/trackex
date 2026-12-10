#if os(iOS) || os(macOS)
import CoreGraphics
import MapKit
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// A tile source with nothing in memory whose every key is partial: each load schedules a retry.
final class PartialTiles: RouteTileProviding, Sendable {
    let retryAsks = Mutex(0)
    func cachedTile(_ key: RouteTileKey) -> RouteTile? { nil }
    func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] { [] }
    func refresh() async -> RouteTileRefresh { .none }
    func trimMemory() {}
    func retryDate(for keys: [RouteTileKey]) -> Date? {
        retryAsks.withLock { $0 += 1 }
        return keys.isEmpty ? nil : Date()
    }
}

/// APP-10: work started by the all-time map ends with it, or when superseded.
@Suite struct MapLifetimeTests {
    @Test func aPartialTileRetryScheduledBeforeTheMapWentAwayDoesNotRepaintIt() async throws {
        let tiles = PartialTiles()
        let renderer = RouteTileOverlayRenderer(overlay: RouteTileOverlay(), tiles: tiles)
        let invalidated = Mutex<[MKMapRect?]>([])
        renderer.show(enabled: true, clipCircles: [], revision: 1, generation: 1)
        renderer.invalidationHook.withLock { $0 = { rect in invalidated.withLock { $0.append(rect) } } }
        let key = try #require(RouteTileKey(z: 10, x: 512, y: 340))
        let rect = RouteTileGeometry.mapRect(key)
        let context = try #require(CGContext(
            data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        renderer.draw(rect, zoomScale: MKZoomScale(256 / rect.size.width), in: context)
        await waitUntil { tiles.retryAsks.withLock { $0 } > 1 }
        #expect(tiles.retryAsks.withLock { $0 } > 1, "the load scheduled a retry")

        renderer.stopLoading()
        try await Task.sleep(for: .seconds(RouteTileOverlayRenderer.minimumRetryDelay + 0.5))
        #expect(invalidated.withLock { $0 }.isEmpty, "a stopped renderer is not drawn again")
    }

    @MainActor
    @Test func aSupersededOrStoppedPreparationIsCancelled() async throws {
        let history = MapStubHistory(levels: [3: MapFixture.days(["2026-06-10", "2026-06-11"])])
        let tiles = PendingTiles()
        let model = MapModel(history: history, zones: nil, tiles: tiles)
        await model.load()
        let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
        driver.refresh(model, wantsBounds: false)
        // Pending points alone (same generation): prepared off the main actor.
        tiles.pending.withLock { $0 = [DayTrack(date: LocalDay("2026-06-12")!, lines: [MapFixture.line([(0, 0), (50, 50)])])] }
        await model.reload()
        driver.refresh(model, wantsBounds: false)
        let first = try #require(driver.preparationWork)
        model.contentRevision += 1
        driver.refresh(model, wantsBounds: false)
        #expect(first.isCancelled, "a newer revision cancels the detached preparation itself")
        let second = try #require(driver.preparationWork)
        driver.stop()
        #expect(second.isCancelled, "leaving the map cancels it")
    }
}
#endif
