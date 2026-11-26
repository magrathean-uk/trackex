import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

@MainActor
@Suite("Map freshness")
struct MapFreshnessTests {
    @Test("The freshness shown belongs to the level on screen, also when a saved level is restored")
    func freshnessFollowsTheDisplayedLevel() async {
        let coarse = MapFixture.days(["2025-06-01", "2026-03-04", "2026-11-13"])
        let history = MapStubHistory(levels: [3: coarse, 0: MapFixture.days(["2026-11-13"])])
        await history.setOrigin(.cache)
        await history.setCacheCause(.unreachable)
        let model = MapModel(history: history, zones: nil)
        await model.load()
        #expect(model.displayedFreshness?.origin == .cache)
        #expect(model.displayedFreshness?.cause == .unreachable)

        // The hub is back; the finer level comes from it.
        await history.setOrigin(.hub)
        await history.setCacheCause(nil)
        await model.zoomChanged(metresPerPoint: 1)
        #expect(model.displayedLevel == 0)
        #expect(model.displayedFreshness?.origin == .hub)

        // Zooming back restores the saved level: its own freshness shows, not the last fetch's.
        await model.zoomChanged(metresPerPoint: 500)
        #expect(model.displayedLevel == 3)
        #expect(model.displayedFreshness?.origin == .cache)
        #expect(model.displayedFreshness?.cause == .unreachable)
        #expect(model.isStale)
    }
}
