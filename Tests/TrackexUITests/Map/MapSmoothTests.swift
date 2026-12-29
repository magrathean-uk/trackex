#if os(iOS) || os(macOS)
import Foundation
import MapKit
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// Map smoothness (M2): which tile stands in for a missing one, and what each change repaints.
@Suite struct MapSmoothTests {
    private func tile(_ key: RouteTileKey) -> RouteTile {
        RouteTile(key: key, segments: RouteTileSegment.bytes([RouteTileSegment(x1: 1, y1: 1, x2: 9, y2: 9)]))
    }

    @Test func aMissingTileFallsBackToItsTileThenChildrenThenAnAncestorUpToTwoLevels() {
        let key = RouteTileKey(z: 12, x: 100, y: 200)!
        let grandparent = key.ancestor(levels: 2)!
        var cache: [RouteTileKey: RouteTile] = [grandparent: tile(grandparent)]
        // Only the grandparent: it stands in for the whole tile, clipped to it.
        #expect(RouteTileHitTest.plan([key], from: { cache[$0] }) == [RouteTileDrawItem(tile: tile(grandparent), clips: [key])])
        // Three levels up is too coarse: nothing.
        let far = key.ancestor(levels: 3)!
        #expect(RouteTileHitTest.plan([key], from: { [far: tile(far)][$0] }).isEmpty)
        // Two children: drawn as they are, the grandparent only in the other two quadrants.
        cache[key.children[1]] = tile(key.children[1])
        cache[key.children[2]] = tile(key.children[2])
        let mixed = RouteTileHitTest.plan([key], from: { cache[$0] })
        #expect(mixed.map(\.tile.key) == [key.children[1], key.children[2], grandparent])
        #expect(mixed.last?.clips == [key.children[0], key.children[3]])
        // The tile itself wins over everything.
        cache[key] = tile(key)
        #expect(RouteTileHitTest.plan([key], from: { cache[$0] }) == [RouteTileDrawItem(tile: tile(key), clips: nil)])
    }

    @Test func oneAncestorStandingInForSeveralTilesIsDrawnOnceWithEveryArea() {
        let a = RouteTileKey(z: 12, x: 100, y: 200)!, b = RouteTileKey(z: 12, x: 101, y: 200)!
        let parent = a.ancestor(levels: 1)!
        let plan = RouteTileHitTest.plan([a, b], from: { $0 == parent ? tile(parent) : nil })
        #expect(plan == [RouteTileDrawItem(tile: tile(parent), clips: [a, b])])
    }

    @Test func aPrefetchedTileOfAnotherZoomRepaintsOnlyWhereItStandsIn() {
        let key = RouteTileKey(z: 12, x: 100, y: 200)!
        let parent = key.ancestor(levels: 1)!, child = key.children[0]
        var cache: [RouteTileKey: RouteTile] = [:]
        // Nothing of zoom 12 in memory: a parent or child arriving stands in, so it repaints.
        #expect(RouteTileGeometry.changesDrawing(parent, atZoom: 12, cache: { cache[$0] }))
        #expect(RouteTileGeometry.changesDrawing(child, atZoom: 12, cache: { cache[$0] }))
        // With the zoom 12 tiles under them in memory, a prefetch changes nothing drawn.
        for sibling in parent.children { cache[sibling] = tile(sibling) }
        #expect(!RouteTileGeometry.changesDrawing(parent, atZoom: 12, cache: { cache[$0] }))
        #expect(!RouteTileGeometry.changesDrawing(child, atZoom: 12, cache: { cache[$0] }))
        // The drawn zoom, the z12 stand-in and an unknown zoom always repaint; far zooms never.
        #expect(RouteTileGeometry.changesDrawing(key, atZoom: 12, cache: { cache[$0] }))
        #expect(RouteTileGeometry.changesDrawing(key, atZoom: 15, cache: { cache[$0] }))
        #expect(RouteTileGeometry.changesDrawing(child, atZoom: nil, cache: { cache[$0] }))
        #expect(!RouteTileGeometry.changesDrawing(RouteTileKey(z: 15, x: 800, y: 1_600)!, atZoom: 11, cache: { _ in nil }))
    }

    final class Sink: Sendable {
        let rects = Mutex<[MKMapRect?]>([])
        var all: [MKMapRect?] { rects.withLock { $0 } }
        func clear() { rects.withLock { $0 = [] } }
    }

    @Test func theTileOverlayRepaintsWhollyOnlyWhenWhatTilesShowChanged() {
        let renderer = RouteTileOverlayRenderer(overlay: RouteTileOverlay(), tiles: NoTiles())
        let sink = Sink()
        renderer.invalidationHook.withLock { $0 = { rect in sink.rects.withLock { $0.append(rect) } } }
        renderer.show(enabled: true, clipCircles: [], revision: 1, generation: 1)
        #expect(sink.all.count == 1 && sink.all[0] == nil)
        sink.clear()
        // A new revision of the same generation (pending points, today's read): nothing here.
        renderer.show(enabled: true, clipCircles: [], revision: 2, generation: 1)
        #expect(sink.all.isEmpty)
        // A deletion or a zone (generation), tiles off, or new clip circles: everything.
        renderer.show(enabled: true, clipCircles: [], revision: 3, generation: 2)
        renderer.show(enabled: false, clipCircles: [], revision: 4, generation: 2)
        let zone = ZoneCircle(centre: Coordinate(latitude: 1, longitude: 1), radiusMetres: 100)
        renderer.show(enabled: false, clipCircles: [zone], revision: 5, generation: 2)
        #expect(sink.all.count == 3 && sink.all.allSatisfy { $0 == nil })
        // An arrived tile: its own area only.
        sink.clear()
        let key = RouteTileKey(z: 10, x: 5, y: 7)!
        renderer.invalidate(RouteTileGeometry.mapRect(key))
        #expect(sink.all.count == 1)
        #expect(sink.all.first.flatMap { $0 }.map { MKMapRectEqualToRect($0, RouteTileGeometry.mapRect(key)) } == true)
    }

    @Test func aNewPendingPointRepaintsOnlyTheAreaItTouches() {
        let day = LocalDay("2026-06-14")!
        func line(_ points: [(Double, Double)]) -> TrackLine {
            TrackLine(coordinates: points.map { Coordinate(latitude: $0.0, longitude: $0.1) }, source: .phone, meanSpeed: 1, visits: 1)
        }
        let home = line([(10, 10), (10.01, 10.01)])
        let away = line([(20, 20), (20.01, 20.01)])
        let before = GlowOverlayContent(days: [DayTrack(date: day, lines: [home, away])], clipCircles: [], revision: 1)
        let grown = line([(20, 20), (20.01, 20.01), (20.02, 20.02)])
        let after = GlowOverlayContent(days: [DayTrack(date: day, lines: [home, grown])], clipCircles: [], revision: 2)
        let areas = try? #require(after.changedAreas(from: before))
        // The grown line's old and new bounds; the untouched line is not repainted.
        #expect(areas?.count == 2)
        let homeBounds = before.entries[0].bounds
        #expect(areas?.contains { $0.intersects(homeBounds) } == false)
        // New clip circles reshape every line: the whole overlay.
        let zone = ZoneCircle(centre: Coordinate(latitude: 10, longitude: 10), radiusMetres: 50)
        let clipped = GlowOverlayContent(days: [DayTrack(date: day, lines: [home, grown])], clipCircles: [zone], revision: 3)
        #expect(clipped.changedAreas(from: after) == nil)
    }

    @MainActor
    @Test func pendingPointsKeepTheDrawGenerationAndADeletionMovesIt() async {
        let history = MapStubHistory(levels: [3: MapFixture.days(["2026-06-10", "2026-06-11"])])
        let tiles = PendingTiles()
        let model = MapModel(history: history, zones: nil, tiles: tiles)
        await model.load()
        let generation = model.drawGeneration
        let revision = model.contentRevision
        tiles.pending.withLock {
            $0 = [DayTrack(date: LocalDay("2026-06-12")!, lines: [MapFixture.line([(0, 0), (50, 50)])])]
        }
        await model.reload()
        #expect(model.contentRevision > revision)
        #expect(model.drawGeneration == generation)
        await history.deleteDay(LocalDay("2026-06-10")!)
        await model.reload()
        #expect(model.drawGeneration > generation)
    }
}

/// M4: the tap index finds what a scan of every vertex finds, and reads land through the off-main preparation.
@Suite struct MapHitIndexTests {
    @Test func theIndexFindsTheSameDayAsAFullScan() {
        var days: [DayTrack] = []
        for index in 0..<40 {
            let east = Double(index % 8) * 700, north = Double(index / 8) * 600
            let date = LocalDay(year: 2026, month: 1 + index / 28, day: 1 + index % 28)!
            days.append(DayTrack(date: date, lines: [
                MapFixture.line([(east, north), (east + 400, north + 150), (east + 900, north - 80)]),
                MapFixture.line([(east - 300, north + 300), (east - 250, north + 320)])
            ]))
        }
        let index = MapHitIndex(days: days)
        var hits = 0
        for x in stride(from: -600.0, through: 6_500, by: 137) {
            for y in stride(from: -400.0, through: 3_400, by: 113) {
                let tap = MapFixture.coordinate(x, y)
                for tolerance in [5.0, 60, 400] {
                    let scanned = MapHitTest.day(at: tap, toleranceMetres: tolerance, in: days, clipCircles: [])
                    let indexed = MapHitTest.day(
                        at: tap, toleranceMetres: tolerance, in: index.candidates(at: tap, toleranceMetres: tolerance),
                        clipCircles: [])
                    #expect(indexed == scanned, "tap \(x), \(y) at \(tolerance) m")
                    if scanned != nil { hits += 1 }
                }
            }
        }
        #expect(hits > 100)
    }

    @Test func theIndexReachesOverTheAntimeridian() {
        let day = LocalDay("2026-03-01")!
        let line = TrackLine(
            coordinates: [Coordinate(latitude: 10, longitude: 179.9999), Coordinate(latitude: 10.001, longitude: 179.99995)],
            source: .phone, meanSpeed: nil, visits: 1)
        let index = MapHitIndex(days: [DayTrack(date: day, lines: [line])])
        let tap = Coordinate(latitude: 10, longitude: -179.9999)
        #expect(MapHitTest.day(at: tap, toleranceMetres: 50, in: index.candidates(at: tap, toleranceMetres: 50), clipCircles: []) == day)
    }

    @MainActor
    @Test func aReadIsPreparedOffTheMainActorAndTappable() async {
        let days = MapFixture.days(["2026-06-10", "2026-06-11", "2026-06-12"])
        let history = MapStubHistory(levels: [MapSimplification.coarsest: days])
        let model = MapModel(history: history, zones: nil)
        await model.load()
        #expect(model.allDays.map(\.date) == days.map(\.date))
        #expect(model.hitIndex[MapSimplification.coarsest] != nil)
        // The second day's line runs east-west at 500 m north.
        #expect(model.open(at: MapFixture.coordinate(0, 500), toleranceMetres: 30) == LocalDay("2026-06-11"))
        // The same read again changes nothing drawn: the revision stays.
        let revision = model.contentRevision
        await model.reload()
        #expect(model.contentRevision == revision)
    }
}

/// Every batch the scheduler hands over, and whether its task was cancelled by the end.
final class LoadRecorder: Sendable {
    let batches = Mutex<[[RouteTileKey]]>([])
    let cancelled = Mutex(0)
    /// While set, a load waits until cancelled or released.
    let hold = Mutex(false)

    func load(_ keys: [RouteTileKey]) async {
        batches.withLock { $0.append(keys) }
        while hold.withLock({ $0 }), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        if Task.isCancelled { cancelled.withLock { $0 += 1 } }
    }

    var all: [[RouteTileKey]] { batches.withLock { $0 } }
}

func waitUntil(_ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(5)
    while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
}

/// Waits for an event, not for a time: the bound is only there so a lost event fails with `what` instead of
/// hanging, and is long enough that a machine under load never reaches it.
nonisolated(nonsending) func requireEvent(_ what: String, seconds: Double = 60, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    try #require(condition(), "never happened: \(what)")
}

/// Debounced, cancellable tile loading (M3).
@Suite struct RouteTileLoadSchedulerTests {
    private let a = RouteTileKey(z: 12, x: 100, y: 200)!
    private let b = RouteTileKey(z: 12, x: 101, y: 200)!

    @Test func draggedRequestsLoadAsOneBatchThenPrefetchOneLevelEachWay() async throws {
        let scheduler = RouteTileLoadScheduler(cached: { _ in nil })
        defer { scheduler.stop() }
        let recorder = LoadRecorder()
        scheduler.cameraMoved(toZoom: 12)
        scheduler.request([a], drawn: [a]) { await recorder.load($0) }
        scheduler.request([b, a], drawn: [b]) { await recorder.load($0) }
        try await requireEvent("the batch and its prefetch loaded") { recorder.all.count >= 2 }
        let batches = recorder.all
        #expect(batches.first == [a, b], "one batch for both draws, each key once")
        // The warm lane: the shared parent, then the eight children, nine keys and each once.
        let parent = a.ancestor(levels: 1)!
        #expect(batches.count == 2)
        let warm = batches[1]
        #expect(warm.count == 9)
        #expect(warm.first == parent)
        #expect(Set(warm) == Set([parent] + a.children + b.children))
    }

    @Test func thePrefetchLeavesOutAChildInMemory() async throws {
        let inMemory = a.children[2]
        let scheduler = RouteTileLoadScheduler(cached: { key in
            key == inMemory ? RouteTile(key: key, segments: RouteTileSegment.bytes([])) : nil
        })
        defer { scheduler.stop() }
        let recorder = LoadRecorder()
        scheduler.cameraMoved(toZoom: 12)
        scheduler.request([a], drawn: [a]) { await recorder.load($0) }
        try await requireEvent("the batch and its prefetch loaded") { recorder.all.count >= 2 }
        let warm = recorder.all[1]
        #expect(warm.count == 4)
        #expect(warm.first == a.ancestor(levels: 1))
        #expect(Set(warm.dropFirst()) == Set(a.children.filter { $0 != inMemory }))
    }

    @Test func aCameraMoveDropsPendingAndRunningLoadsOfFarZooms() async throws {
        let scheduler = RouteTileLoadScheduler(cached: { _ in nil })
        defer { scheduler.stop() }
        let recorder = LoadRecorder()
        recorder.hold.withLock { $0 = true }
        scheduler.cameraMoved(toZoom: 12)
        scheduler.request([a], drawn: [a]) { await recorder.load($0) }
        await waitUntil { recorder.all.count == 1 }
        let epoch = scheduler.epoch
        // One level away: the running batch stays.
        scheduler.cameraMoved(toZoom: 13)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(recorder.cancelled.withLock { $0 } == 0)
        // Three levels away: cancelled, and a key queued for the old zoom is never loaded.
        scheduler.cameraMoved(toZoom: 15)
        #expect(scheduler.epoch == epoch + 2)
        await waitUntil { recorder.cancelled.withLock { $0 } == 1 }
        #expect(recorder.cancelled.withLock { $0 } == 1)
        recorder.hold.withLock { $0 = false }
        let near = RouteTileKey(z: 15, x: 800, y: 1_600)!
        scheduler.request([b, near], drawn: [near]) { await recorder.load($0) }
        scheduler.cameraMoved(toZoom: 16)
        try await requireEvent("the near key loaded") { recorder.all.count >= 2 }
        #expect(recorder.all[1] == [near], "the z12 key was dropped before its batch")
    }

    @Test func stoppingCancelsEveryLoadAndIgnoresLaterRequests() async {
        let scheduler = RouteTileLoadScheduler(cached: { _ in nil })
        let recorder = LoadRecorder()
        recorder.hold.withLock { $0 = true }
        scheduler.request([a], drawn: [a]) { await recorder.load($0) }
        await waitUntil { recorder.all.count == 1 }
        scheduler.stop()
        await waitUntil { recorder.cancelled.withLock { $0 } == 1 }
        #expect(recorder.cancelled.withLock { $0 } == 1)
        scheduler.request([b], drawn: [b]) { await recorder.load($0) }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(recorder.all.count == 1)
    }
}

/// A tile source with nothing in it.
final class NoTiles: RouteTileProviding, Sendable {
    func cachedTile(_ key: RouteTileKey) -> RouteTile? { nil }
    func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] { [] }
    func refresh() async -> RouteTileRefresh { RouteTileRefresh(tilesAllowed: false, pending: []) }
    func trimMemory() {}
}

/// A tile source that refuses tiles and reports settable pending points.
final class PendingTiles: RouteTileProviding, Sendable {
    let pending = Mutex<[DayTrack]>([])
    func cachedTile(_ key: RouteTileKey) -> RouteTile? { nil }
    func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] { [] }
    func refresh() async -> RouteTileRefresh { RouteTileRefresh(tilesAllowed: false, pending: pending.withLock { $0 }) }
    func trimMemory() {}
}
#endif
