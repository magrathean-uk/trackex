import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// The open Day reading again (#177) and a purge landing during a detail read (#181).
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

    @Test func failedRulesReadDuringRefreshRequiresRetry() async {
        let rig = make()
        await rig.model.load()
        #expect(rig.model.canExport)
        await rig.history.setFailClip(true)
        await rig.model.refresh()
        if case .failed = rig.model.phase {} else { Issue.record("Rules failure must withdraw the day") }
        #expect(!rig.model.canExport)
        await rig.history.setFailClip(false)
        await rig.model.load()
        #expect(rig.model.phase == .ready)
        #expect(rig.model.canExport)
    }

    /// The figures and the chart of an earlier read are not shown while the day is read again under new rules, nor
    /// after that failed; a saved copy, a failed refresh and a day without points still are.
    @Test func readingsAreWithdrawnWithTheDayTheyCameFrom() async {
        let rig = make()
        #expect(rig.model.readings == .reading)
        await rig.model.load()
        #expect(rig.model.readings == .shown)

        await rig.history.holdNextDay()
        let again = Task { await rig.model.load() }
        await rig.history.waitUntilDayHeld()
        #expect(rig.model.chart != nil && rig.model.stats.pointCount > 0, "the old values are still in the model")
        #expect(rig.model.readings == .reading)
        await rig.history.setFailClip(true)
        await rig.history.releaseDay()
        await again.value
        #expect(rig.model.chart != nil)
        #expect(rig.model.readings == .withdrawn)

        await rig.history.setFailClip(false)
        await rig.history.setOrigin(.cache, cause: .unreachable, partial: true)
        await rig.model.load()
        #expect(rig.model.fromCache && rig.model.readings == .shown)
        await rig.history.setFailing(true)
        await rig.model.refresh()
        #expect(rig.model.refreshFailed && rig.model.readings == .shown)

        let empty = make(points: [])
        await empty.model.load()
        #expect(empty.model.points.isEmpty && empty.model.readings == .shown)
    }

    @Test func readingsAreWithdrawnWhileTheDayIsDeletedAndAfter() async {
        let deletions = ChartsDeletions(script: [.pending(localDeleted: 11)])
        let model = DayModel(day: day, history: ChartsHistory(points: ChartsFixture.steady), deletions: deletions)
        await model.load()
        await deletions.setFailDelete(true)
        let failing = model.confirmDelete()
        #expect(model.readings == .withdrawn)
        #expect(model.coverage.coverage == "Deleting this day.", "the emptied sheet says why")
        await failing?.value
        #expect(model.readings == .shown, "nothing was deleted")
        #expect(model.coverage.coverage != "Deleting this day.")
        await deletions.setFailDelete(false)
        await model.confirmDelete()?.value
        #expect(model.dayIsGone && model.readings == .withdrawn)
    }

    @Test func recoveryHoldWithdrawsThePreviouslyDisplayedRoute() async {
        let rig = make()
        await rig.model.load()
        #expect(!rig.model.points.isEmpty)
        await rig.history.setRecoveryHeld()
        await rig.model.refresh()
        #expect(rig.model.cacheCause == .recoveryHeld)
        #expect(rig.model.points.isEmpty && rig.model.lines.isEmpty)
        #expect(!rig.model.canExport)
    }

    /// #181: a purge reported while the detail is read applies to the points returned: the scrub runs on them,
    /// with the deleted areas read after the detail.
    @Test("A purge that lands while the detail is read is applied before the day shows")
    func purgeDuringRead() async {
        let rig = make()
        // Covers the points at 0 m and 100 m east, all recorded before the deletion.
        let area = PurgedArea(
            circle: ZoneCircle(centre: Coordinate(latitude: 51, longitude: 0), radiusMetres: 150),
            deletedAt: ChartsFixture.start.addingTimeInterval(1000), confirmedAt: nil)
        await rig.history.purgeWhileReadingDay([area])
        await rig.model.load()
        #expect(rig.model.purgedAreas == [area])
        #expect(rig.model.points.count == ChartsFixture.steady.count - 2)
        #expect(!rig.model.points.contains { area.covers($0) })
    }

    /// The neighbours a hold took away are read again with the day, by Try Again and by a refresh alike.
    @Test(arguments: [false, true])
    func neighboursComeBackWhenAHoldEnds(byTryAgain: Bool) async throws {
        let rig = make()
        let previous = try #require(LocalDay("2026-11-12")), next = try #require(LocalDay("2026-11-20"))
        await rig.history.setDayList([previous, day, next].map {
            DaySummary(date: $0, distanceMetres: 100, durationSeconds: 60, maxSpeed: 1, pointCount: 10)
        })
        await rig.model.load()
        await rig.model.loadNeighbours()
        #expect(rig.model.previousDay == previous && rig.model.nextDay == next)
        await rig.history.setRecoveryHeld()
        await rig.model.refresh()
        #expect(rig.model.previousDay == nil && rig.model.nextDay == nil)

        await rig.history.setRecoveryHeld(false)
        if byTryAgain { await rig.model.load() } else { await rig.model.refresh() }
        #expect(rig.model.phase == .ready)
        #expect(rig.model.previousDay == previous && rig.model.nextDay == next)
        // Known neighbours are not asked for again with every refresh.
        let asked = await rig.history.dayRequests.count
        await rig.model.refresh()
        #expect(await rig.history.dayRequests.count == asked)
    }

    @Test func neighboursComeBackAfterAFirstReadThatFailed() async throws {
        let rig = make()
        let previous = try #require(LocalDay("2026-11-12"))
        await rig.history.setDayList([
            DaySummary(date: previous, distanceMetres: 100, durationSeconds: 60, maxSpeed: 1, pointCount: 10)
        ])
        await rig.history.setFailing(true)
        await rig.history.setFailDays(true)
        await rig.model.load()
        await rig.model.loadNeighbours()
        #expect(rig.model.previousDay == nil)
        await rig.history.setFailing(false)
        await rig.history.setFailDays(false)
        await rig.model.load()
        #expect(rig.model.previousDay == previous)
    }

    /// #178: offline on an older hub, Day finds its neighbours in the index windows build 17 saved (its own last
    /// window ended with this year), not only in the fixed decades.
    @Test("Day finds its neighbours offline in the windows build 17 saved")
    func neighboursFromBuild17Windows() async {
        let rig = make()
        func summary(_ text: String) -> DaySummary {
            DaySummary(date: LocalDay(text)!, distanceMetres: 100, durationSeconds: 60, maxSpeed: 1, pointCount: 10)
        }
        await rig.history.setDayList([summary("2003-05-01"), summary("2026-11-13"), summary("2026-11-20")])
        let thisYear = Calendar(identifier: .gregorian).component(.year, from: Date())
        await rig.history.setSavedRanges(DayRangeWindows.windows(
            from: LocalDay("1970-01-01")!, to: LocalDay(year: thisYear, month: 12, day: 31)!))
        await rig.history.setFailDays(true)
        await rig.model.loadNeighbours()
        #expect(rig.model.previousDay == LocalDay("2003-05-01"))
        #expect(rig.model.nextDay == LocalDay("2026-11-20"))
    }
}
