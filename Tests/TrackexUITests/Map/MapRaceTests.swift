import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// Reads that end after the map has moved on to another level or period.
@MainActor
@Suite("Map read races")
struct MapRaceTests {
    /// Thirty older days and nothing today, so what is read while tiles are held (today alone) comes back empty.
    private let olderDays = bigHistory(days: 30, vertices: 20)

    private func answer(allowed: Bool, vertices: Int = 1_000_000) -> RouteTileRefresh {
        RouteTileRefresh(tilesAllowed: allowed, pending: [], summary: RouteTileSummary(
            revision: "r1", days: olderDays.map(\.date), vertices: vertices,
            bounds: .init(west: -0.5, south: 50.5, east: 0.5, north: 51.5), points: 0))
    }

    @Test("A late read of the whole history does not replace today read after the tiles took over, held or not",
          arguments: [true, false])
    func aLateWholeReadDoesNotReplaceToday(tilesAllowed: Bool) async {
        let history = MapStubHistory(levels: [3: olderDays, 0: olderDays])
        let tiles = StubTiles(answer(allowed: true, vertices: 600))
        let model = MapModel(history: history, zones: nil, tiles: tiles)
        await model.load()

        await history.holdNextTracks()
        let zoom = Task { await model.zoomChanged(metresPerPoint: 1) }
        #expect(await history.waitUntilHolding())
        tiles.answer.withLock { $0 = answer(allowed: tilesAllowed) }
        await model.reload()
        let confirmed = model.lastConfirmedAt
        await history.release()
        await zoom.value

        #expect(model.displayedLevel == 0)
        #expect(model.allDays.isEmpty, "today has no route; the older days belong to the tiles or are held")
        #expect(model.lastConfirmedAt == confirmed)
        #expect(model.routesHeldForTiles == !tilesAllowed)
    }

    /// A model whose zoom read at level 0 is parked after the map went back to the level 3 it already holds.
    private func leftBehind(
        _ history: MapStubHistory, _ tiles: StubTiles
    ) async -> (model: MapModel, zoom: Task<Void, Never>) {
        let model = MapModel(history: history, zones: nil, tiles: tiles)
        await model.load()
        await history.holdNextTracks()
        let zoom = Task { await model.zoomChanged(metresPerPoint: 1) }
        #expect(await history.waitUntilHolding())
        await model.zoomChanged(metresPerPoint: 500)
        #expect(model.displayedLevel == 3)
        return (model, zoom)
    }

    @Test("A late failure of a zoom read left behind does not mark the routes on screen", arguments: [false, true])
    func aLateFailureOfAnotherLevelIsNotShown(todayTookOver: Bool) async {
        let history = MapStubHistory(levels: [3: olderDays, 0: olderDays])
        let tiles = StubTiles(answer(allowed: true, vertices: 600))
        let (model, zoom) = await leftBehind(history, tiles)
        if todayTookOver {
            tiles.answer.withLock { $0 = answer(allowed: true) }
            await model.reload()
        }
        await history.failHeldTracks(MapStubError())
        await history.release()
        await zoom.value

        #expect(!model.refreshFailedOverContent)
        #expect(model.coverageNotice == nil)
    }

    @Test("A late reply of a zoom read left behind does not clear a failed refresh or confirm the history",
          arguments: [600, 1_000_000])
    func aLateReplyOfAnotherLevelConfirmsNothing(vertices: Int) async {
        let history = MapStubHistory(levels: [3: olderDays, 0: olderDays])
        let (model, zoom) = await leftBehind(history, StubTiles(answer(allowed: true, vertices: vertices)))
        await history.setFailing(true)
        await model.reload()
        #expect(model.refreshFailedOverContent)
        let confirmed = model.lastConfirmedAt
        let fetched = model.lastFetchedAt
        await history.release()
        await zoom.value

        #expect(model.refreshFailedOverContent)
        #expect(model.lastConfirmedAt == confirmed)
        #expect(model.lastFetchedAt == fetched)
    }

    @Test("A late saved copy of another level does not hold the history on screen")
    func aLateSavedCopyOfAnotherLevelDoesNotHold() async {
        let history = MapStubHistory(levels: [3: olderDays, 0: olderDays])
        var small = answer(allowed: true, vertices: 600)
        small.recovery = .managed(identity: "fixture", generation: 2, revision: 8)
        let model = MapModel(history: history, zones: nil, tiles: StubTiles(small))
        await model.load()
        await history.setOrigin(.cache)
        await history.holdNextTracks()
        let zoom = Task { await model.zoomChanged(metresPerPoint: 1) }
        #expect(await history.waitUntilHolding())
        await model.zoomChanged(metresPerPoint: 500)
        await history.release()
        await zoom.value

        #expect(model.recoveryHold == nil)
        #expect(model.phase == .ready)
        #expect(model.allDays.count == olderDays.count)
    }

    @Test("A recovery hold from a zoom read left behind still clears the map")
    func aLateHoldOfAnotherLevelStillHolds() async {
        let history = MapStubHistory(levels: [3: olderDays, 0: olderDays])
        let (model, zoom) = await leftBehind(history, StubTiles(answer(allowed: true, vertices: 600)))
        await history.failHeldTracks(HubError.server(status: 503, code: "history_unavailable"))
        await history.release()
        await zoom.value

        #expect(model.recoveryHold != nil)
        #expect(model.allDays.isEmpty)
    }

    @Test("Held routes have no spoken day count, and a foreground check lifts the hold without waiting a minute")
    func aForegroundCheckLiftsTheHold() async {
        let tiles = StubTiles(answer(allowed: false))
        let model = MapModel(history: MapStubHistory(levels: [3: olderDays]), zones: nil, tiles: tiles)
        await model.load()
        #expect(model.lastFetchedAt != nil, "today was read, which starts the minute")
        #expect(model.spokenDayCount == nil)

        tiles.answer.withLock { $0 = answer(allowed: true) }
        await model.reloadIfStale()
        #expect(!model.routesHeldForTiles)
        #expect(model.spokenDayCount == olderDays.count)
    }
}
