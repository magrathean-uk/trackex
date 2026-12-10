import Foundation
import Testing
import TrackexCore
import MapKit
@testable import TrackexUI

/// A model over a spy history (`MapStubHistory` counts every `tracks(period:level:)` call) and a stub tile source.
struct SpyRig {
    let model: MapModel
    let spy: MapStubHistory
    let tiles: StubTiles
}

/// Zooming with and without hub tiles (item 9A; the 9D spy test): tile mode never loads a finer whole-history
/// level, and the tile decision does not change with the zoom.
@MainActor
@Suite("Map tile mode and zoom")
struct MapTileZoomTests {
    private let pendingDay = LocalDay("2025-06-01")!
    private var pending: [DayTrack] { [DayTrack(date: pendingDay, lines: [MapFixture.line([(0, 0), (100, 100)])])] }

    /// Every simplification level holds `days`, as the hub's would.
    private func spyModel(levels: [Int: [DayTrack]], answer: RouteTileRefresh) async -> SpyRig {
        let spy = MapStubHistory(levels: levels)
        let tiles = StubTiles(answer)
        let model = MapModel(history: spy, zones: nil, tiles: tiles)
        await model.load()
        return SpyRig(model: model, spy: spy, tiles: tiles)
    }

    /// A metres-per-point for each level, finest last.
    private let zoomsCoarseToFine = [500.0, 60, 25, 8, 1]

    @Test func inTileModeZoomingFromTheCoarsestToTheFinestFetchesNoFinerLevel() async {
        let large = bigHistory(days: 30, vertices: 1_000)
        let rigModel = await spyModel(
            levels: [3: large, 2: large, 1: large, 0: large], answer: .init(tilesAllowed: true, pending: []))
        let model = rigModel.model
        let spy = rigModel.spy
        #expect(model.drawsFromTiles)
        for metresPerPoint in zoomsCoarseToFine {
            await model.zoomChanged(metresPerPoint: metresPerPoint)
            #expect(model.drawsFromTiles)
            #expect(model.displayedLevel == MapSimplification.coarsest)
        }
        #expect(model.requestedLevel == 0, "the zoom is still followed")
        #expect(await spy.trackCalls.map(\.level) == [MapSimplification.coarsest])
        // Zooming back out reads nothing either.
        for metresPerPoint in zoomsCoarseToFine.reversed() { await model.zoomChanged(metresPerPoint: metresPerPoint) }
        #expect(await spy.trackCalls.map(\.level) == [MapSimplification.coarsest])
    }

    @Test func inTileModeAZoomedInReloadReadsOnlyTheCoarsestLevel() async {
        let large = bigHistory(days: 30, vertices: 1_000)
        let rigModel = await spyModel(levels: [3: large, 0: large], answer: .init(tilesAllowed: true, pending: []))
        let model = rigModel.model
        let spy = rigModel.spy
        await model.zoomChanged(metresPerPoint: 1)
        await model.reload()
        #expect(await spy.trackCalls.map(\.level) == [3, 3])
        #expect(model.displayedLevel == 3)
    }

    @Test func theTileDecisionIsTheSameAtEveryZoomForOneHistory() async {
        // The coarsest level is small but the finest holds many more vertices (as real levels do): the
        // decision follows the coarsest level, so it never swaps renderers when the zoom changes.
        let coarse = bigHistory(days: 3, vertices: 100)
        let fine = bigHistory(days: 30, vertices: 1_000)
        #expect(!MapTileMode.isLarge(coarse))
        #expect(MapTileMode.isLarge(fine))
        let rigSmall = await spyModel(
            levels: [3: coarse, 2: coarse, 1: fine, 0: fine], answer: .init(tilesAllowed: true, pending: []))
        let small = rigSmall.model
        for metresPerPoint in zoomsCoarseToFine {
            await small.zoomChanged(metresPerPoint: metresPerPoint)
            #expect(!small.drawsFromTiles, "\(metresPerPoint) m/pt")
        }
        #expect(small.displayedLevel == 0)

        // The other way round: a large coarsest level draws tiles at every zoom.
        let rigLarge = await spyModel(
            levels: [3: fine, 2: coarse, 1: coarse, 0: coarse], answer: .init(tilesAllowed: true, pending: []))
        let large = rigLarge.model
        for metresPerPoint in zoomsCoarseToFine {
            await large.zoomChanged(metresPerPoint: metresPerPoint)
            #expect(large.drawsFromTiles, "\(metresPerPoint) m/pt")
        }
    }

    @Test func withTilesOffZoomingStillFetchesTheFinerLevel() async {
        let large = bigHistory(days: 30, vertices: 1_000)
        // The tile source refuses tiles (an unconfirmed deletion, or a hub without them).
        let rigRefused = await spyModel(levels: [3: large, 0: large], answer: .none)
        let refused = rigRefused.model
        let refusedSpy = rigRefused.spy
        await refused.zoomChanged(metresPerPoint: 1)
        #expect(await refusedSpy.trackCalls.map(\.level) == [3, 0])
        #expect(refused.displayedLevel == 0)

        // A small history draws locally, so the finer level is fetched too.
        let small = bigHistory(days: 3, vertices: 100)
        let rigLocal = await spyModel(
            levels: [3: small, 0: small], answer: .init(tilesAllowed: true, pending: []))
        let local = rigLocal.model
        let localSpy = rigLocal.spy
        await local.zoomChanged(metresPerPoint: 1)
        #expect(await localSpy.trackCalls.map(\.level) == [3, 0])

        // No tile source at all: the build 13 behaviour.
        let plain = MapStubHistory(levels: [3: large, 0: large])
        let model = MapModel(history: plain, zones: nil)
        await model.load()
        await model.zoomChanged(metresPerPoint: 1)
        #expect(await plain.trackCalls.map(\.level) == [3, 0])
    }

    @Test func whenTilesTurnOffWhileZoomedInTheRequestedLevelIsFetchedThenAndTilesOnShowTheCoarsestAgain() async {
        let large = bigHistory(days: 30, vertices: 1_000)
        let rigModel = await spyModel(
            levels: [3: large, 0: large], answer: .init(tilesAllowed: true, pending: []))
        let model = rigModel.model
        let spy = rigModel.spy
        let tiles = rigModel.tiles
        await model.zoomChanged(metresPerPoint: 1)
        #expect(model.drawsFromTiles)
        #expect(await spy.trackCalls.map(\.level) == [3])

        // The hub refuses tiles from now on: the reload asks the tile source first (B3b), so it reads the
        // requested level alone and draws it locally.
        tiles.answer.withLock { $0 = .none }
        await model.reload()
        #expect(!model.drawsFromTiles)
        #expect(model.displayedLevel == 0)
        #expect(await spy.trackCalls.map(\.level) == [3, 0])

        // Tiles are back: the coarsest level is on screen again and no finer one is read.
        tiles.answer.withLock { $0 = .init(tilesAllowed: true, pending: []) }
        await model.reload()
        #expect(model.drawsFromTiles)
        #expect(model.displayedLevel == MapSimplification.coarsest)
        // That reload read the coarsest level alone: the tile answer came before the read.
        #expect(await spy.trackCalls.map(\.level) == [3, 0, 3])
        await model.zoomChanged(metresPerPoint: 500)
        await model.zoomChanged(metresPerPoint: 1)
        #expect(await spy.trackCalls.count == 3)
    }

    @Test func aMapZoomedBeforeItsFirstLoadEndsOnTheCoarsestLevelInTileMode() async {
        let large = bigHistory(days: 30, vertices: 1_000)
        let spy = MapStubHistory(levels: [3: large, 0: large])
        let model = MapModel(history: spy, zones: nil, tiles: StubTiles(.init(tilesAllowed: true, pending: [])))
        await model.zoomChanged(metresPerPoint: 1)  // before anything says tiles apply
        await model.load()
        #expect(model.drawsFromTiles)
        #expect(model.displayedLevel == MapSimplification.coarsest)
    }

    @Test func tileModeFitsFromTheCoarsestDaysWithoutBuildingTheDrawIndex() {
        let days = bigHistory(days: 3, vertices: 50) + [DayTrack(date: pendingDay, lines: [MapFixture.line([(0, 0)])])]
        let content = GlowOverlayContent(days: days, clipCircles: [], revision: 0)
        #expect(!content.bounds.isNull)
        #expect(MKMapRectEqualToRect(GlowOverlayContent.bounds(of: days), content.bounds))
        #expect(GlowOverlayContent.bounds(of: []).isNull)
    }

    @Test func todaysDaysAreTakenWithoutTheRestOfTheHistory() async {
        let history = bigHistory(days: 30, vertices: 1_000)
        let rigModel = await spyModel(levels: [3: history], answer: .init(tilesAllowed: true, pending: pending))
        let model = rigModel.model
        #expect(model.displayedDays(on: history[7].date) == [history[7]])
        #expect(model.displayedDays(on: nil).isEmpty)
        #expect(model.displayedDays(on: LocalDay("2030-01-01")!).isEmpty)
    }

    // MARK: B3b: the hub's tile summary replaces the whole-history read

    private func summary(vertices: Int, days: [LocalDay] = [], revision: String = "r1", points: Int = 0) -> RouteTileSummary {
        RouteTileSummary(
            revision: revision, days: days, vertices: vertices,
            bounds: .init(west: -0.5, south: 50.5, east: 0.5, north: 51.5), points: points)
    }

    /// A large history whose last day is today, so the today read has something to stroke.
    private func historyEndingToday() -> (days: [DayTrack], today: LocalDay) {
        let today = MapTileMode.today()!
        var days = bigHistory(days: 30, vertices: 1_000)
        days.append(DayTrack(date: today, lines: [MapFixture.line([(0, 0), (500, 500)])]))
        return (days, today)
    }

    @Test func withTheSummaryTileModeReadsOnlyTodayNeverTheWholeHistory() async {
        let (history, today) = historyEndingToday()
        let answer = RouteTileRefresh(
            tilesAllowed: true, pending: [], summary: summary(vertices: 1_000_000, days: history.map(\.date)))
        let rig = await spyModel(levels: [3: history, 2: history, 1: history, 0: history], answer: answer)
        let model = rig.model
        #expect(model.drawsFromTiles)
        #expect(model.phase == .ready)
        #expect(await rig.spy.trackCalls.map(\.period) == [.day(today)])
        #expect(await rig.spy.trackCalls.map(\.level) == [MapSimplification.coarsest])
        #expect(model.locallyDrawnDays(today: today).map(\.date) == [today])
        #expect(model.recordedDayCount == history.count)
        #expect(model.tileSummaryBounds == answer.summary?.bounds)
        for metresPerPoint in zoomsCoarseToFine + zoomsCoarseToFine.reversed() {
            await model.zoomChanged(metresPerPoint: metresPerPoint)
        }
        await model.reload()
        let calls = await rig.spy.trackCalls
        #expect(calls.map(\.period) == [.day(today), .day(today)])
        #expect(!calls.contains { $0.period == .all })
    }

    @Test func aSmallSummaryDrawsLocallyFromTheWholeHistory() async {
        let (history, _) = historyEndingToday()
        let answer = RouteTileRefresh(tilesAllowed: true, pending: [], summary: summary(vertices: MapTileMode.minimumVertices - 1))
        let rig = await spyModel(levels: [3: history], answer: answer)
        #expect(!rig.model.drawsFromTiles)
        #expect(await rig.spy.trackCalls.map(\.period) == [.all])
        #expect(rig.model.allDays.count == history.count)
        #expect(rig.model.tileSummaryBounds == nil)
    }

    @Test func tilesHeldBackAboveTheLocalBudgetNeverDrawTheHistoryLocally() async {
        // M1: tiles off for a large history (a deletion the hub has not confirmed) used to read and stroke the
        // whole history at the coarsest level. Above the local budget only today and the pending points are
        // drawn, and the map says the routes are held.
        let (history, today) = historyEndingToday()
        let large = summary(vertices: 1_000_000)
        let rig = await spyModel(
            levels: [3: history, 0: history], answer: .init(tilesAllowed: true, pending: [], summary: large))
        let model = rig.model
        await model.zoomChanged(metresPerPoint: 1)
        rig.tiles.answer.withLock { $0 = .init(tilesAllowed: false, pending: [], summary: large) }
        await model.reload()
        #expect(!model.drawsFromTiles)
        #expect(model.routesHeldForTiles)
        #expect(model.displayedLevel == MapSimplification.coarsest)
        #expect(model.locallyDrawnDays(today: today).map(\.date) == [today])
        for metresPerPoint in zoomsCoarseToFine { await model.zoomChanged(metresPerPoint: metresPerPoint) }
        // On again: today alone is read and shown at the coarsest level.
        rig.tiles.answer.withLock { $0 = .init(tilesAllowed: true, pending: [], summary: large) }
        await model.reload()
        #expect(model.drawsFromTiles)
        #expect(!model.routesHeldForTiles)
        #expect(model.allDays.map(\.date) == [today])
        let calls = await rig.spy.trackCalls
        #expect(!calls.contains { $0.period == .all })
        #expect(calls.map(\.level).allSatisfy { $0 == MapSimplification.coarsest })
    }

    @Test func theLocalBudgetSwitchesAtTwelveThousandVertices() async {
        // M1: below the budget the phone strokes the whole history itself; from it on, tiles alone, held or not.
        #expect(MapTileMode.minimumVertices == 12_000)
        let (history, today) = historyEndingToday()
        for (vertices, points, tiles) in [(11_999, 0, false), (12_000, 0, true), (0, 168_000, true), (0, 167_999, false)] {
            let answer = summary(vertices: vertices, points: points)
            for allowed in [true, false] {
                let rig = await spyModel(
                    levels: [3: history, 0: history], answer: .init(tilesAllowed: allowed, pending: [], summary: answer))
                let calls = await rig.spy.trackCalls
                #expect(rig.model.drawsFromTiles == (tiles && allowed), "\(vertices) vertices, \(points) points")
                #expect(rig.model.routesHeldForTiles == (tiles && !allowed))
                // Above the budget the whole history is never read to be drawn locally.
                #expect(calls.contains { $0.period == .all } == !tiles)
                if tiles { #expect(rig.model.locallyDrawnDays(today: today).allSatisfy { $0.date == today }) }
            }
        }
        // Without the summary the coarsest level decides, at the same budget.
        #expect(!MapTileMode.isLarge(bigHistory(days: 11, vertices: 1_000)))
        #expect(MapTileMode.isLarge(bigHistory(days: 12, vertices: 1_000)))
    }

    @Test func aColdSummaryOfALargeHistoryStillDrawsFromTiles() async {
        // Blocker 7: just after migration the hub counts no vertices; its points decide.
        let (history, today) = historyEndingToday()
        let cold = summary(vertices: 0, points: 20_000_000)
        let rig = await spyModel(levels: [3: history], answer: .init(tilesAllowed: true, pending: [], summary: cold))
        #expect(rig.model.drawsFromTiles)
        #expect(await rig.spy.trackCalls.map(\.period) == [.day(today)])
    }

    @Test func aDeletionDuringAReloadTurnsTilesOffBeforeTheRunningReadEnds() async {
        // Blocker 1: the reload a deletion asks for was queued behind the running read, and tiles kept drawing.
        let (history, today) = historyEndingToday()
        let rig = await spyModel(
            levels: [3: history], answer: .init(tilesAllowed: true, pending: [], summary: summary(vertices: 1_000_000)))
        let model = rig.model
        #expect(model.drawsFromTiles)
        await rig.spy.holdNextTracks()
        let running = Task { await model.reload() }
        let deadline = Date().addingTimeInterval(5)
        while await !rig.spy.isHolding, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(await rig.spy.isHolding)
        await rig.spy.deleteDay(today)
        rig.tiles.deletionsAllow.withLock { $0 = false }
        await model.reload()
        #expect(!model.drawsFromTiles, "tiles are off while the running read still waits")
        await rig.spy.release()
        await running.value
        #expect(!model.drawsFromTiles)
    }

    @Test func offlineWithCachedTilesAndNoSavedTodayTheMapIsReady() async {
        let (history, _) = historyEndingToday()
        let spy = MapStubHistory(levels: [3: history])
        await spy.setFailing(true)
        let tiles = StubTiles(.init(tilesAllowed: true, pending: [], hasCache: true, summary: summary(vertices: 1_000_000)))
        let model = MapModel(history: spy, zones: nil, tiles: tiles)
        await model.load()
        #expect(model.phase == .ready)
        #expect(model.isStale)
        #expect(model.drawsFromTiles)
        #expect(await spy.trackCalls.allSatisfy { $0.period != .all })
    }

    /// APP-08: a large summary with tiles held back (an unconfirmed deletion) reads today alone; when that read
    /// fails with nothing on screen the first load ends held and stale, not loading for good, and the next
    /// foreground refresh retries with the tiles still held.
    @Test func aFailedTodayReadUnderTheDeletionHoldEndsTheFirstLoadWithARetry() async {
        let (history, today) = historyEndingToday()
        let answer = RouteTileRefresh(
            tilesAllowed: false, pending: [], summary: summary(vertices: 1_000_000, days: history.map(\.date)))
        let spy = MapStubHistory(levels: [3: history])
        await spy.setFailing(true)
        let tiles = StubTiles(answer)
        let model = MapModel(history: spy, zones: nil, tiles: tiles)

        await model.load()

        #expect(await spy.trackCalls.map(\.period) == [.day(today)])
        #expect(model.routesHeldForTiles)
        #expect(!model.drawsFromTiles)
        #expect(model.phase == .ready)
        #expect(model.isStale)

        await spy.setFailing(false)
        await model.reloadIfStale()
        #expect(await spy.trackCalls.map(\.period) == [.day(today), .day(today)])
        #expect(!model.drawsFromTiles)
        #expect(model.phase == .ready)
        #expect(!model.isStale)
        #expect(model.locallyDrawnDays(today: today).map(\.date) == [today])
    }
}
