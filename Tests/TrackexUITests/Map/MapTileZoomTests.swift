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

        // The hub refuses tiles from now on: the reload draws the requested level locally.
        tiles.answer.withLock { $0 = .none }
        await model.reload()
        #expect(!model.drawsFromTiles)
        #expect(model.displayedLevel == 0)
        #expect(await spy.trackCalls.map(\.level) == [3, 3, 0])

        // Tiles are back: the coarsest level is on screen again and no finer one is read.
        tiles.answer.withLock { $0 = .init(tilesAllowed: true, pending: []) }
        await model.reload()
        #expect(model.drawsFromTiles)
        #expect(model.displayedLevel == MapSimplification.coarsest)
        // That reload read level 0 (tiles were still off when it began) and then the coarsest level again.
        #expect(await spy.trackCalls.map(\.level) == [3, 3, 0, 0, 3])
        await model.zoomChanged(metresPerPoint: 500)
        await model.zoomChanged(metresPerPoint: 1)
        #expect(await spy.trackCalls.count == 5)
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
}
