import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// Which tracks replies tell the tile source the days the hub holds (`noteHubDays`). It drops every cached tile when a
/// day it knew is missing, so a wrong or needless notice costs the saved map.
@MainActor
@Suite struct HubDayNoticeTests {
    @Test func onlyACompleteHubReplyOfTheWholeHistoryTellsTheTileSourceItsDays() async {
        let level = MapSimplification.coarsest
        let history = bigHistory(days: 3, vertices: 10)
        let all = Set(history.map(\.date))
        let stub = MapStubHistory(levels: [level: history])
        let tiles = StubTiles(RouteTileRefresh(tilesAllowed: true, pending: []))
        let model = MapModel(history: stub, zones: nil, tiles: tiles)
        func noted() -> [Set<LocalDay>] { tiles.notedDays.withLock { $0 } }
        await model.load()
        #expect(noted() == [all], "one notice for one reply")

        // A reply that leaves days out, and the saved copy, say nothing about what the hub holds.
        await stub.setIncomplete(true)
        await stub.setDays([], level: level)
        await model.reload()
        #expect(noted() == [all], "an incomplete reply")
        await stub.setIncomplete(false)
        await stub.setOrigin(.cache)
        await model.reload()
        #expect(noted() == [all], "the saved copy")

        // The hub holds nothing any more: a complete empty reply says so, once.
        await stub.setOrigin(.hub)
        await model.reload()
        #expect(noted() == [all, []], "a complete empty reply")
        // A day listed twice is one day of one notice.
        await stub.setDays([history[0], history[1], history[0]], level: level)
        await model.reload()
        #expect(noted() == [all, [], [history[0].date, history[1].date]], "a repeated date")
        // A read of today alone lists no other day.
        await model.fetch(level, period: .day(history[0].date), force: true)
        #expect(noted().count == 3, "today alone")
        #expect(await stub.trackCalls.map(\.period) == Array(repeating: .all, count: 5) + [.day(history[0].date)])
    }

    @Test(arguments: [10, MapTileMode.minimumVertices])
    func withATileSummaryNoTracksReplyTellsTheTileSourceItsDays(vertices: Int) async throws {
        // The store takes the days from the summary: a small history still reads every track, a large one today alone.
        let history = bigHistory(days: 3, vertices: 10)
        let summary = RouteTileSummary(revision: "1", days: history.map(\.date), vertices: vertices, bounds: nil)
        let stub = MapStubHistory(levels: [MapSimplification.coarsest: history])
        let tiles = StubTiles(RouteTileRefresh(tilesAllowed: true, pending: [], summary: summary))
        let now = Date(timeIntervalSince1970: 1_781_438_400)
        let model = MapModel(history: stub, zones: nil, now: { now }, tiles: tiles)
        await model.load()
        await model.reload()
        let today = try #require(MapTileMode.today(now: now))
        let period: TrackPeriod = vertices < MapTileMode.minimumVertices ? .all : .day(today)
        #expect(await stub.trackCalls.map(\.period) == [period, period])
        #expect(tiles.notedDays.withLock { $0 } == [])
    }
}
