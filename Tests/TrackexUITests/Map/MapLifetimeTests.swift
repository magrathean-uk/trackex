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
    /// The retry is held at `retryWoke` while the map goes away, so it cannot repaint first, however slowly this
    /// test runs. The gate ignores cancellation and only the test opens it: stopping must have cancelled the held
    /// retry, and once released it must end without invalidating anything.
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
        let held = Mutex(false)
        let (release, continuation) = AsyncStream<Void>.makeStream()
        // One task reads the stream and every woken retry awaits that task, which a cancelled retry cannot cut short.
        let gate = Task.detached { for await _ in release {} }
        // Releases the retry also when a requirement below throws.
        defer { continuation.finish() }
        renderer.retryWoke.withLock { hook in
            hook = {
                held.withLock { $0 = true }
                await gate.value
            }
        }
        renderer.draw(rect, zoomScale: MKZoomScale(256 / rect.size.width), in: context)
        try await requireEvent("a retry woke and is held") { held.withLock { $0 } }
        #expect(invalidated.withLock { $0 }.isEmpty, "a held retry has not repainted")

        let pending = renderer.pendingRetries
        try #require(!pending.isEmpty)
        renderer.stopLoading()
        #expect(pending.allSatisfy { $0.isCancelled }, "stopping cancels the retries it had scheduled")
        continuation.finish()
        for retry in pending { await retry.value }
        #expect(renderer.pendingRetries.isEmpty, "stopping empties the retry registry")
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

    /// APP-10: a retry that has woken and is waiting for the main actor when the map goes away does not repaint it.
    @MainActor
    @Test func aRetryWaitingForTheMainActorAtTeardownDoesNotRepaint() async throws {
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
        let awake = Mutex(false)
        let (release, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        renderer.retryWoke.withLock { hook in
            hook = {
                awake.withLock { $0 = true }
                for await _ in release { break }
            }
        }
        renderer.draw(rect, zoomScale: MKZoomScale(256 / rect.size.width), in: context)
        try await requireEvent("the retry reached the main actor handoff") { awake.withLock { $0 } }
        let pending = renderer.pendingRetries
        try #require(!pending.isEmpty)
        renderer.stopLoading()
        continuation.finish()
        for retry in pending { await retry.value }
        #expect(invalidated.withLock { $0 }.isEmpty, "a retry left waiting at teardown does not repaint the map")
    }

    /// APP-10: building and comparing glow content stop inside their loops once the work is cancelled.
    @Test func geometryBuildAndComparisonStopWhenCancelled() {
        let days = (0..<200).map { index in
            DayTrack(date: LocalDay("2026-06-10")!, lines: [MapFixture.line([(Double(index), 0), (Double(index), 50)])])
        }
        let checks = Mutex(0)
        let built = GlowOverlayContent.prepared(days: days, clipCircles: [], revision: 1) {
            checks.withLock { $0 += 1 }
            return true
        }
        #expect(built == nil)
        #expect(checks.withLock { $0 } == 1, "the build stops at the first check")
        let full = GlowOverlayContent(days: days, clipCircles: [], revision: 1)
        checks.withLock { $0 = 0 }
        let areas = full.changedAreas(from: .empty) {
            checks.withLock { $0 += 1 }
            return true
        }
        #expect(areas == nil)
        #expect(checks.withLock { $0 } == 1, "the comparison stops at the first check")
    }

    /// APP-10: a cancellation that comes after every day is read stops the index sort, and one that comes after the
    /// first two comparison loops stops the final pass over the previous lines.
    @Test func theIndexSortAndTheFinalComparisonPassStopWhenCancelled() {
        let days = (0..<200).map { index in
            DayTrack(date: LocalDay("2026-06-10")!, lines: [MapFixture.line([(Double(200 - index), 0), (Double(200 - index), 50)])])
        }
        let checks = Mutex(0)
        // One check per day and one after the entries: cancelled from the next one on, which only the sort makes.
        let built = GlowOverlayContent.prepared(days: days, clipCircles: [], revision: 1) {
            checks.withLock { $0 += 1; return $0 > days.count + 1 }
        }
        #expect(built == nil)
        let full = GlowOverlayContent(days: days, clipCircles: [], revision: 1)
        let previous = GlowOverlayContent(days: Array(days.dropLast()), clipCircles: [], revision: 0)
        let strides = { (count: Int) in (count + GlowOverlayContent.cancellationStride - 1) / GlowOverlayContent.cancellationStride }
        let before = strides(previous.entries.count) + strides(full.entries.count)
        checks.withLock { $0 = 0 }
        let areas = full.changedAreas(from: previous) {
            checks.withLock { $0 += 1; return $0 > before }
        }
        #expect(areas == nil)
        #expect(full.changedAreas(from: previous) != nil, "uncancelled, the comparison answers")
    }

    /// APP-10: with a clip circle every edge is looked at for the visible bounds, and that walk stops too, within a
    /// long line as well as between lines.
    @Test func cuttingTheLinesAtTheClipCirclesStopsWhenCancelled() {
        let edges = GlowOverlayContent.cancellationStride * 4
        let days = [DayTrack(
            date: LocalDay("2026-06-10")!, lines: [MapFixture.line((0...edges).map { (Double($0) * 10, 0) })])]
        let zone = ZoneCircle(centre: MapFixture.coordinate(0, 5_000), radiusMetres: 100)
        let checks = Mutex(0)
        // One check for the day, one after the entries and one for the line: cancelled from the next one on.
        let built = GlowOverlayContent.prepared(days: days, clipCircles: [zone], revision: 1) {
            checks.withLock { $0 += 1; return $0 > 3 }
        }
        #expect(built == nil)
        #expect(checks.withLock { $0 } == 4, "the walk stops at the first check that says so")
        let whole = GlowOverlayContent.prepared(days: days, clipCircles: [zone], revision: 1) { false }
        #expect(whole?.visibleBounds.isNull == false)
    }
}
#endif
