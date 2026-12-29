#if os(iOS) || os(macOS)
import CoreGraphics
import MapKit
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// A tile source that has each key once it was asked for.
private final class CallbackTestTiles: RouteTileProviding, Sendable {
    private let loaded = Mutex(Set<RouteTileKey>())

    func cachedTile(_ key: RouteTileKey) -> RouteTile? {
        loaded.withLock { $0.contains(key) }
            ? RouteTile(key: key, segments: RouteTileSegment.bytes([RouteTileSegment(x1: 1, y1: 1, x2: 2, y2: 2)])) : nil
    }
    func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] {
        loaded.withLock { loaded in keys.filter { loaded.insert($0).inserted } }
    }
    func refresh() async -> RouteTileRefresh { .none }
    func trimMemory() {}
}

private struct Delivered: Equatable {
    var arrivals = 0
    var invalidations = 0
    var reports = 0
}

/// Callbacks queued for the main actor when the map goes away are not delivered.
@Suite struct RouteTileCallbacksTests {
    @Test(arguments: [true, false])
    func queuedCallbacksReachOnlyALiveRenderer(dismantled: Bool) async throws {
        var renderer: RouteTileOverlayRenderer? = RouteTileOverlayRenderer(overlay: RouteTileOverlay(), tiles: CallbackTestTiles())
        weak let released = renderer
        let delivered = Mutex(Delivered())
        let queued = Mutex<[Task<Void, Never>]>([])
        let open = Mutex(false)
        defer { open.withLock { $0 = true } }
        renderer?.show(enabled: true, clipCircles: [], revision: 1, generation: 1)
        renderer?.invalidationHook.withLock { $0 = { _ in delivered.withLock { $0.invalidations += 1 } } }
        renderer?.onTilesArrived = { delivered.withLock { $0.arrivals += 1 } }
        renderer?.onTileCoverage = { _ in delivered.withLock { $0.reports += 1 } }
        renderer?.deliveryHold.withLock { hold in
            hold = { while !open.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) } }
        }
        renderer?.deliveryQueued.withLock { $0 = { task in queued.withLock { $0.append(task) } } }
        let key = try #require(RouteTileKey(z: 10, x: 512, y: 340))
        let rect = RouteTileGeometry.mapRect(key)
        let context = try #require(CGContext(
            data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        renderer?.draw(rect, zoomScale: MKZoomScale(256 / rect.size.width), in: context)
        // The first load queues the arrival, the invalidation and the coverage report.
        try await requireEvent("the three callbacks were queued") { queued.withLock { $0.count } >= 3 }
        #expect(delivered.withLock { $0 } == Delivered(), "delivery is held")

        if dismantled {
            renderer?.stopLoading()
            renderer = nil
            try await requireEvent("no queued callback keeps the renderer") { released == nil }
        }
        open.withLock { $0 = true }
        for task in queued.withLock({ $0 }) { await task.value }

        let result = delivered.withLock { $0 }
        if dismantled {
            #expect(result == Delivered(), "nothing is delivered after teardown")
        } else {
            #expect(result.arrivals > 0)
            #expect(result.invalidations > 0)
            #expect(result.reports > 0)
            renderer?.stopLoading()
        }
    }
}
#endif
