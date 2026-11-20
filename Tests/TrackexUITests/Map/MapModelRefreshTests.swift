import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

@MainActor
@Suite("Map model refresh during the first load")
struct MapModelRefreshTests {
    private let dates = ["2025-06-01", "2026-03-04", "2026-11-12", "2026-11-13"]

    @Test("An upload that lands during the very first load queues one more read")
    func uploadDuringFirstLoadQueuesRefresh() async {
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil)

        await history.holdNextTracks()
        let first = Task { await model.load() }
        while await !history.isHolding { await Task.yield() }
        #expect(model.phase == .loading)
        await history.setDays(MapFixture.days(dates + ["2026-11-14"]), level: 3)
        await model.reloadIfStale(maxAge: 0)
        // A plain foreground check during the first load adds nothing.
        await model.reloadIfStale()
        #expect(await history.trackCalls.count == 1)

        await history.release()
        await first.value
        #expect(await history.trackCalls.count == 2)
        #expect(model.allDays.map(\.date.description).contains("2026-11-14"))
    }

    @Test("Upload ticks within a minute make one refresh; an import run's end, a reload and a period change are immediate")
    func backgroundRefreshesAreCoalesced() async {
        let clock = MapTestClock()
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil, now: { clock.now })
        await model.load()
        #expect(await history.trackCalls.count == 1)

        for _ in 0..<10 {
            clock.advance(5)
            await model.refreshAfterUpload()
        }
        #expect(await history.trackCalls.count == 2)

        clock.advance(61)
        await model.refreshAfterUpload()
        #expect(await history.trackCalls.count == 3)

        clock.advance(1)
        await model.refreshAfterImport()
        #expect(await history.trackCalls.count == 4)

        clock.advance(1)
        await model.refreshAfterUpload()
        #expect(await history.trackCalls.count == 4)

        await model.reload()
        #expect(await history.trackCalls.count == 5)
        model.selectPeriod(.year)
        #expect(await history.trackCalls.count == 5)
    }

    @Test("The saved copy's caption follows why it is showing")
    func staleCauseFollowsTheReply() async {
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil)
        await history.setOrigin(.cache)
        await history.setCacheCause(.slow)
        await model.load()
        #expect(model.staleCause == .slow)
        #expect(model.staleCause?.mapCaption == "Showing saved map while the hub catches up")
        await history.setCacheCause(.unreachable)
        await model.reload()
        #expect(model.staleCause == .unreachable)
        await history.setOrigin(.hub)
        await model.reload()
        #expect(model.staleCause == nil)
    }
}
