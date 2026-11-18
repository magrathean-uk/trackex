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
}
