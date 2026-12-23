import CoreGraphics
import Foundation
import MapKit
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// Partial, retained and pending history against a fully refreshed map (#292), on synthetic days.
@MainActor
@Suite("Map coverage")
struct MapCoverageTests {
    private let pendingDay = LocalDay("2026-11-13")!
    private var pending: [DayTrack] { [DayTrack(date: pendingDay, lines: [MapFixture.line([(0, 0), (100, 100)])])] }
    private let at = Date(timeIntervalSince1970: 1_700_000_000)

    private func loaded(_ days: [DayTrack] = MapFixture.days(["2026-03-04", "2026-03-05"])) async -> (MapModel, MapStubHistory) {
        let history = MapStubHistory(levels: [MapSimplification.coarsest: days])
        let model = MapModel(history: history, zones: nil)
        await model.load()
        return (model, history)
    }

    @Test("A pending-only route is content: it is counted and the map is not empty")
    func pendingOnlyRouteIsNotEmpty() async {
        let history = MapStubHistory(levels: [:])
        let tiles = StubTiles(RouteTileRefresh(tilesAllowed: true, pending: pending))
        let model = MapModel(history: history, zones: nil, tiles: tiles)
        await model.load()
        #expect(model.recordedDayCount == 0)
        #expect(model.visibleDayCount == 1)
        #expect(!model.isConfirmedEmpty)
    }

    @Test("A genuinely empty, confirmed history keeps the empty state")
    func genuinelyEmptyHistory() async {
        let (model, _) = await loaded([])
        #expect(model.visibleDayCount == 0)
        #expect(model.isConfirmedEmpty)
    }

    @Test("An empty answer that is only a saved copy is not a confirmed empty history")
    func savedEmptyIsNotConfirmed() async {
        let history = MapStubHistory(levels: [:])
        await history.setOrigin(.cache)
        let model = MapModel(history: history, zones: nil)
        await model.load()
        #expect(!model.isConfirmedEmpty)
    }

    @Test("A mixed reply conveys uncertainty and confirms nothing")
    func mixedReply() async {
        let history = MapStubHistory(levels: [MapSimplification.coarsest: MapFixture.days(["2026-03-04"])])
        await history.setIncomplete(true)
        let model = MapModel(history: history, zones: nil)
        await model.load()
        #expect(model.displayedFreshness?.uncertainty == .partialReply)
        #expect(model.coverageNotice?.retry == true)
        #expect(model.lastConfirmedAt == nil)
        #expect(model.displayedFreshness?.isConfirmedComplete == false)
        #expect(!model.isConfirmedEmpty)
    }

    @Test("A failed refresh keeps the lines, says so once, and leaves the confirmed time alone")
    func failedRefreshOverLines() async throws {
        let (model, history) = await loaded()
        let confirmed = try #require(model.lastConfirmedAt)
        #expect(model.coverageNotice == nil)
        #expect(model.displayedFreshness?.isConfirmedComplete == true)

        await history.setFailing(true)
        await model.reload()
        #expect(model.allDays.count == 2, "usable geometry is retained")
        #expect(model.displayedFreshness?.uncertainty == .refreshFailed)
        #expect(model.coverageNotice?.caption.contains("last refresh failed") == true)
        #expect(model.coverageNotice?.retry == true)
        #expect(model.lastConfirmedAt == confirmed)
        #expect(model.displayedFreshness?.lastConfirmedAt == confirmed)

        // A success clears the notice and moves the confirmed time on.
        await history.setFailing(false)
        await model.reload()
        #expect(model.coverageNotice == nil)
        #expect(model.displayedFreshness?.isConfirmedComplete == true)
        let later = try #require(model.lastConfirmedAt)
        #expect(later >= confirmed)
    }

    @Test("A tile missing after loading shows the notice, and arriving tiles alone do not")
    func missingTile() async {
        let (model, _) = await loaded()
        #expect(model.coverageNotice == nil)
        model.noteTileCoverage(missing: true)
        #expect(model.displayedFreshness?.uncertainty == .tilesMissing)
        #expect(model.coverageNotice != nil)
        model.noteTileCoverage(missing: false)
        #expect(model.coverageNotice == nil)
    }

    @Test("A saved copy is the saved-copy notice, not a second coverage notice")
    func savedCopyHasItsOwnNotice() async {
        let history = MapStubHistory(levels: [MapSimplification.coarsest: MapFixture.days(["2026-03-04"])])
        await history.setOrigin(.cache)
        let model = MapModel(history: history, zones: nil)
        await model.load()
        #expect(model.isStale)
        #expect(model.coverageNotice == nil)
        #expect(model.displayedFreshness?.uncertainty == .savedCopy(nil))
        #expect(model.lastConfirmedAt == nil)
    }

    @Test("Settings readings: confirmed time only when complete; an empty outbox cannot certify")
    func readings() {
        let moment: (Date) -> String = { _ in "10:00" }
        let complete = HistoryFreshness(origin: .hub, fetchedAt: at, lastConfirmedAt: at)
        #expect(complete.isConfirmedComplete && complete.headline == nil)
        #expect(complete.reading(moment: moment) == "Updated 10:00")

        let failed = HistoryFreshness(origin: .hub, fetchedAt: at, refreshFailed: true, lastConfirmedAt: at)
        #expect(failed.reading(moment: moment) == "Refresh failed")
        #expect(failed.detail(moment: moment)?.contains("Last confirmed 10:00") == true)
        #expect(failed.headline == "Map may be out of date")

        let partial = HistoryFreshness(origin: .hub, fetchedAt: at, partialReply: true)
        #expect(partial.reading(moment: moment) == "Partly loaded")
        #expect(partial.detail(moment: moment)?.contains("Nothing confirmed yet") == true)
        #expect(!partial.isConfirmedComplete)

        let tiles = HistoryFreshness(origin: .hub, fetchedAt: at, tilesMissing: true, lastConfirmedAt: at)
        #expect(tiles.headline == "Some routes are missing")

        // Hub origin with no confirmed time is not complete either.
        #expect(!HistoryFreshness(origin: .hub, fetchedAt: at).isConfirmedComplete)
    }
}

#if os(iOS) || os(macOS)
/// A tile source whose requests fail until told otherwise, answering `retryDate` as `RouteTileStore` does.
private final class FailingTiles: RouteTileProviding, Sendable {
    let failing = Mutex(true)
    /// When every complete tile is due for a held-back revalidation.
    let held = Mutex<Date?>(nil)
    private let loaded = Mutex(Set<RouteTileKey>())

    func cachedTile(_ key: RouteTileKey) -> RouteTile? {
        loaded.withLock { $0.contains(key) } ? RouteTile(key: key, segments: Data()) : nil
    }
    func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] {
        guard !failing.withLock({ $0 }) else { return [] }
        loaded.withLock { $0.formUnion(keys) }
        return keys
    }
    func retryDate(for keys: [RouteTileKey]) -> Date? {
        guard !keys.isEmpty else { return held.withLock { $0 } }
        return keys.allSatisfy { cachedTile($0) != nil } ? nil : Date(timeIntervalSinceNow: 60)
    }
    func refresh() async -> RouteTileRefresh { .none }
    func trimMemory() {}
}

/// F-083, F-204: what the tile layer itself reports, from its loads.
@Suite("Tile layer coverage")
struct TileLayerCoverageTests {
    @Test("A failed tile is missing until it is in, and a complete one waiting for a revalidation is not")
    func failedThenLoadedThenHeld() async throws {
        let tiles = FailingTiles()
        let renderer = RouteTileOverlayRenderer(overlay: RouteTileOverlay(), tiles: tiles)
        renderer.invalidationHook.withLock { $0 = { _ in } }
        renderer.show(enabled: true, clipCircles: [], revision: 1, generation: 1)
        let reports = Mutex<[Bool]>([])
        renderer.onTileCoverage = { missing in reports.withLock { $0.append(missing) } }
        let key = try #require(RouteTileKey(z: 10, x: 512, y: 340))
        let rect = RouteTileGeometry.mapRect(key)
        let context = try #require(CGContext(
            data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        func draw() { renderer.draw(rect, zoomScale: MKZoomScale(256 / rect.size.width), in: context) }

        draw()
        try await requireEvent("the failed tile was reported", seconds: 10) { reports.withLock { $0.last } == true }
        #expect(!renderer.pendingRetries.isEmpty, "and its area is drawn again later")

        // It comes in while that retry still sleeps (Try Again): the notice goes at once.
        tiles.failing.withLock { $0 = false }
        draw()
        try await requireEvent("the loaded tile cleared the report", seconds: 10) { reports.withLock { $0.last } == false }

        // New history inside the revalidation interval: every tile waits for it, none is missing.
        let before = reports.withLock { $0.count }
        let scheduled = renderer.pendingRetries.count
        tiles.held.withLock { $0 = Date(timeIntervalSinceNow: 60) }
        draw()
        try await requireEvent("the revalidation got its draw", seconds: 10) { renderer.pendingRetries.count > scheduled }
        try await requireEvent("a load was reported", seconds: 10) { reports.withLock { $0.count } > before }
        #expect(reports.withLock { $0.last } == false)
        renderer.stopLoading()
    }
}
#endif
