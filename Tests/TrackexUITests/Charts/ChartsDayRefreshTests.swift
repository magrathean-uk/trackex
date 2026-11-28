import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// The open Day reading again (#177).
@MainActor
@Suite("Charts day refresh")
struct ChartsDayRefreshTests {
    private let day = LocalDay("2026-11-13")!

    private func make(points: [Point] = ChartsFixture.steady) -> (model: DayModel, history: ChartsHistory) {
        let history = ChartsHistory(points: points)
        let deletions = ChartsDeletions(script: [.pending(localDeleted: 11)])
        return (DayModel(day: day, history: history, deletions: deletions), history)
    }

    /// #177: a Day left open reads again on return: the figures and the points an export takes include what was
    /// recorded meanwhile, and an older reply that lands last never replaces a newer one.
    @Test("A refresh shows points recorded since the day opened, never an older reply over a newer one")
    func refreshReadsAgain() async {
        let rig = make()
        let model = rig.model
        await model.load()
        let more = ChartsFixture.steady + [ChartsFixture.point(110, east: 1100, speed: 10)]
        await rig.history.setPoints(more)
        await model.refresh()
        #expect(model.points.count == 12)
        #expect(abs(model.stats.distanceMetres - 1100) < 1)

        await rig.history.holdNextDay()
        let slow = Task { await model.refresh() }
        await rig.history.waitUntilDayHeld()
        await rig.history.setPoints(more + [ChartsFixture.point(120, east: 1200, speed: 10)])
        await model.refresh()
        #expect(model.points.count == 13)
        await rig.history.releaseDay()
        await slow.value
        #expect(model.points.count == 13, "the older reply was dropped")
        #expect(model.phase == .ready)
    }
}
