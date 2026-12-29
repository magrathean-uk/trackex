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

    /// Thirty older days and nothing today, so what is read while tiles are held (today alone) comes back empty.
    private let olderDays = bigHistory(days: 30, vertices: 20)

    private func answer(allowed: Bool, vertices: Int = 1_000_000) -> RouteTileRefresh {
        RouteTileRefresh(tilesAllowed: allowed, pending: [], summary: RouteTileSummary(
            revision: "r1", days: olderDays.map(\.date), vertices: vertices,
            bounds: .init(west: -0.5, south: 50.5, east: 0.5, north: 51.5), points: 0))
    }

    @Test("An empty today under the hold is not an empty history, and the count returns with the tiles")
    func anEmptyTodayUnderTheHoldIsNotAnEmptyHistory() async {
        let tiles = StubTiles(answer(allowed: false))
        let model = MapModel(history: MapStubHistory(levels: [3: olderDays]), zones: nil, tiles: tiles)
        await model.load()
        #expect(model.phase == .ready)
        #expect(model.routesHeldForTiles)
        #expect(model.visibleDayCount == 0)
        #expect(!model.isConfirmedEmpty)
        #expect(model.displayedFreshness?.isConfirmedComplete == false)
        #expect(model.lastConfirmedAt == nil, "today alone confirms nothing of the other days")

        tiles.answer.withLock { $0 = answer(allowed: true) }
        await model.reload()
        #expect(model.visibleDayCount == olderDays.count)
        #expect(!model.isConfirmedEmpty)
        #expect(model.displayedFreshness?.isConfirmedComplete == true)
        #expect(model.coverageNotice == nil)
    }

    @Test("A deletion that turns the tiles off leaves the map unconfirmed at once, before the next read")
    func aDeletionLeavesTheMapUnconfirmedAtOnce() async throws {
        let tiles = StubTiles(answer(allowed: true))
        let model = MapModel(history: MapStubHistory(levels: [3: olderDays]), zones: nil, tiles: tiles)
        await model.load()
        #expect(model.displayedFreshness?.isConfirmedComplete == true)
        let confirmed = try #require(model.lastConfirmedAt)

        tiles.deletionsAllow.withLock { $0 = false }
        await model.checkTileDeletions()
        #expect(model.visibleDayCount == 0)
        #expect(!model.isConfirmedEmpty)
        #expect(model.displayedFreshness?.isConfirmedComplete == false)

        await model.reload()
        #expect(model.displayedFreshness?.lastConfirmedAt == confirmed, "today read under the hold keeps the earlier time")
    }

    @Test("A history that became small enough to draw locally is not empty while it is still to be read")
    func theHistoryStillToBeReadAfterTheHoldIsNotEmpty() async {
        let history = MapStubHistory(levels: [3: olderDays])
        let tiles = StubTiles(answer(allowed: false))
        let model = MapModel(history: history, zones: nil, tiles: tiles)
        await model.load()

        tiles.answer.withLock { $0 = answer(allowed: true, vertices: 600) }
        await history.holdNextTracks()
        let reload = Task { await model.reload() }
        #expect(await history.waitUntilHolding())
        #expect(!model.routesHeldForTiles && !model.drawsFromTiles)
        #expect(!model.isConfirmedEmpty)
        await history.release()
        await reload.value
        #expect(model.visibleDayCount == olderDays.count)
        #expect(model.displayedFreshness?.isConfirmedComplete == true)
    }

    @Test("A late read of today alone does not replace the whole history read after it at the same level")
    func aLateReadOfTodayDoesNotReplaceTheWholeHistory() async {
        let history = MapStubHistory(levels: [3: olderDays, 0: olderDays])
        let tiles = StubTiles(answer(allowed: true))
        let model = MapModel(history: history, zones: nil, tiles: tiles)
        await model.load()

        await history.holdNextTracks()
        let zoom = Task { await model.zoomChanged(metresPerPoint: 1) }
        #expect(await history.waitUntilHolding())
        tiles.answer.withLock { $0 = answer(allowed: true, vertices: 600) }
        await model.reload()
        #expect(model.allDays.count == olderDays.count)

        await history.release()
        await zoom.value
        #expect(model.displayedLevel == 0)
        #expect(model.allDays.count == olderDays.count)
        #expect(await history.trackCalls.filter { $0.level == 0 }.map(\.period).last == .all)
    }

    /// A model whose read of today at level 0 is parked while the whole history, now small enough to draw locally, is
    /// read at that level; then today's read ends, with a saved copy or `error` when asked.
    private func overtaken(
        recovery: RouteTileRecovery = .unverified, savedCopy: Bool = false, error: (any Error)? = nil
    ) async -> MapModel {
        let history = MapStubHistory(levels: [3: olderDays, 0: olderDays])
        var large = answer(allowed: true)
        large.recovery = recovery
        var small = answer(allowed: true, vertices: 600)
        small.recovery = recovery
        let tiles = StubTiles(large)
        let model = MapModel(history: history, zones: nil, tiles: tiles)
        await model.load()
        if savedCopy { await history.setOrigin(.cache) }
        await history.holdNextTracks()
        let zoom = Task { await model.zoomChanged(metresPerPoint: 1) }
        #expect(await history.waitUntilHolding())
        await history.setOrigin(.hub)
        tiles.answer.withLock { $0 = small }
        await model.reload()
        #expect(model.allDays.count == olderDays.count)
        if let error { await history.failHeldTracks(error) }
        await history.release()
        await zoom.value
        return model
    }

    @Test("A late failure for today alone raises no notice over the whole history read after it")
    func aLateFailureOfAnUnwantedReadIsNotShown() async {
        let model = await overtaken(error: MapStubError())
        #expect(model.allDays.count == olderDays.count)
        #expect(!model.refreshFailedOverContent)
        #expect(model.coverageNotice == nil)
    }

    @Test("A late saved copy of today alone does not hold the history the hub has answered since")
    func aLateSavedCopyDoesNotHoldTheHistory() async {
        let model = await overtaken(recovery: .managed(identity: "fixture", generation: 2, revision: 8), savedCopy: true)
        #expect(model.recoveryHold == nil)
        #expect(model.phase == .ready)
        #expect(model.allDays.count == olderDays.count)
    }

    @Test("A late recovery hold still clears the map, whichever read reports it")
    func aLateRecoveryHoldStillHolds() async {
        let model = await overtaken(error: HubError.server(status: 503, code: "history_unavailable"))
        #expect(model.recoveryHold != nil)
        #expect(model.allDays.isEmpty)
    }

    @Test("A failure for the period no longer wanted raises no notice while the wanted one is being read")
    func aFailureWhileTheReplacementIsReadIsNotShown() async {
        let history = MapStubHistory(levels: [3: olderDays, 0: olderDays])
        let model = MapModel(history: history, zones: nil, tiles: StubTiles(answer(allowed: true)))
        await model.load()
        await history.holdNextTracks()
        let zoom = Task { await model.zoomChanged(metresPerPoint: 1) }
        #expect(await history.waitUntilHolding())
        // The wanted read (today at level 0) is parked; one of the whole history fails meanwhile.
        model.handleFetchFailure(MapStubError(), slot: .init(level: 0, period: .all))
        #expect(!model.refreshFailedOverContent)
        // The wanted read's own failure does count.
        await history.failHeldTracks(MapStubError())
        await history.release()
        await zoom.value
        #expect(model.refreshFailedOverContent)
    }
}
