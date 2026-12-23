import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// The map while tiles are held back by an unconfirmed deletion.
@MainActor
@Suite("Map tile hold")
struct MapTileHoldTests {
    /// APP-08: a large summary with tiles held back (an unconfirmed deletion) reads today alone; when that read
    /// fails with nothing on screen the first load ends held and stale, not loading for good, and the next
    /// foreground refresh retries with the tiles still held.
    @Test func aFailedTodayReadUnderTheDeletionHoldEndsTheFirstLoadWithARetry() async {
        let today = MapTileMode.today()!
        var history = bigHistory(days: 30, vertices: 1_000)
        history.append(DayTrack(date: today, lines: [MapFixture.line([(0, 0), (500, 500)])]))
        let answer = RouteTileRefresh(
            tilesAllowed: false, pending: [], summary: RouteTileSummary(
                revision: "r1", days: history.map(\.date), vertices: 1_000_000,
                bounds: .init(west: -0.5, south: 50.5, east: 0.5, north: 51.5), points: 0))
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
        // Nothing saved is on screen: the notice says so and offers Try Again in the map, not "saved history".
        #expect(model.staleNotice.caption == "Map could not be loaded.")
        #expect(model.staleNotice.retry)

        await spy.setFailing(false)
        await model.reloadIfStale()
        #expect(await spy.trackCalls.map(\.period) == [.day(today), .day(today)])
        #expect(!model.drawsFromTiles)
        #expect(model.phase == .ready)
        #expect(!model.isStale)
        #expect(!model.staleNotice.retry)
        #expect(model.locallyDrawnDays(today: today).map(\.date) == [today])
    }

    /// APP-08: when today's read fails while cached tiles or pending routes are on screen, the notice says the map
    /// may be out of date, not that it could not be loaded, and still offers Try Again.
    @Test(arguments: [false, true])
    func aFailedTodayReadOverWhatIsShownSaysTheMapMayBeOutOfDate(cachedTiles: Bool) async {
        let today = MapTileMode.today()!
        let history = bigHistory(days: 30, vertices: 1_000)
        let pending = cachedTiles ? [] : [DayTrack(date: today, lines: [MapFixture.line([(0, 0), (500, 500)])])]
        let answer = RouteTileRefresh(
            tilesAllowed: cachedTiles, pending: pending, hasCache: cachedTiles, summary: RouteTileSummary(
                revision: "r1", days: history.map(\.date), vertices: 1_000_000,
                bounds: .init(west: -0.5, south: 50.5, east: 0.5, north: 51.5), points: 0))
        let spy = MapStubHistory(levels: [3: history])
        await spy.setFailing(true)
        let model = MapModel(history: spy, zones: nil, tiles: StubTiles(answer))

        await model.load()

        #expect(model.loadFailed)
        #expect(cachedTiles ? model.drawsFromTiles : !model.visiblePending.isEmpty)
        #expect(model.staleNotice.caption == "Map may be out of date.")
        #expect(model.staleNotice.retry)
    }

    /// Saved tiles are on the map as soon as the tile source allows them: today's tracks, still waiting for a hub out
    /// of reach, do not keep it at loading. Without saved tiles nothing is drawn yet, and the map says so.
    @Test(arguments: [false, true])
    func savedTilesEndTheLoadingBeforeTodaysTracksAnswer(savedTiles: Bool) async {
        let history = bigHistory(days: 30, vertices: 1_000)
        let answer = RouteTileRefresh(
            tilesAllowed: true, pending: [], hasCache: savedTiles, summary: RouteTileSummary(
                revision: "r1", days: history.map(\.date), vertices: 1_000_000,
                bounds: .init(west: -0.5, south: 50.5, east: 0.5, north: 51.5), points: 0))
        let spy = MapStubHistory(levels: [3: history])
        await spy.holdNextTracks()
        let model = MapModel(history: spy, zones: nil, tiles: StubTiles(answer))

        let load = Task { await model.load() }
        #expect(await spy.waitUntilHolding())
        let expected: MapModel.Phase = savedTiles ? .ready : .loading
        #expect(model.phase == expected)
        await spy.release()
        await load.value
        #expect(model.phase == .ready)
    }
}
