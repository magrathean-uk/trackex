import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

@MainActor
@Suite("Map model trim for the background")
struct MapModelTrimTests {
    private let dates = ["2025-06-01", "2026-03-04", "2026-11-12", "2026-11-13"]

    private func loadedModel(levels: [Int: [DayTrack]]? = nil) async -> (MapModel, MapStubHistory) {
        let history = MapStubHistory(levels: levels ?? [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil)
        await model.load()
        return (model, history)
    }

    @Test("Trimming keeps only the displayed level; a later zoom fetches a dropped level again")
    func trimKeepsDisplayedLevel() async {
        let fine = MapFixture.days(["2026-11-13"])
        let (model, history) = await loadedModel(levels: [3: MapFixture.days(dates), 0: fine])
        await model.zoomChanged(metresPerPoint: 1)
        #expect(model.displayedLevel == 0)
        await model.zoomChanged(metresPerPoint: 500)
        #expect(model.displayedLevel == 3)
        #expect(await history.trackCalls.map(\.level) == [3, 0])

        model.trimForBackground()
        // Level 3 is on screen and stays; level 0 is gone, so zooming in reads it again.
        #expect(model.allDays.count == dates.count)
        await model.zoomChanged(metresPerPoint: 1)
        #expect(model.displayedLevel == 0)
        #expect(model.allDays == fine)
        #expect(await history.trackCalls.map(\.level) == [3, 0, 0])

        // Level 0 is on screen now, so this trim drops level 3.
        model.trimForBackground()
        await model.zoomChanged(metresPerPoint: 500)
        #expect(model.displayedLevel == 3)
        #expect(await history.trackCalls.map(\.level) == [3, 0, 0, 3])
    }

    @Test("Trimming never drops the level on screen, and a reload afterwards still works")
    func trimKeepsScreenAndReloads() async {
        let (model, history) = await loadedModel()
        let before = model.allDays
        let revision = model.contentRevision
        model.trimForBackground()
        model.trimForBackground()
        #expect(model.allDays == before)
        #expect(model.displayedLevel == 3)
        #expect(model.contentRevision == revision)
        await model.reload()
        #expect(model.allDays == before)
        #expect(await history.trackCalls.count == 2)
    }

    @Test("Trimming before anything has loaded does nothing")
    func trimBeforeLoad() async {
        let history = MapStubHistory(levels: [3: MapFixture.days(dates)])
        let model = MapModel(history: history, zones: nil)
        model.trimForBackground()
        await model.load()
        #expect(model.allDays.count == dates.count)
    }
}
