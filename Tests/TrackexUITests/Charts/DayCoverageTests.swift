import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// The date and coverage beside Day export and deletion (#303), on synthetic points.
@MainActor
@Suite("Day coverage")
struct DayCoverageTests {
    private let day = LocalDay("2026-11-13")!

    private func make() -> (model: DayModel, history: ChartsHistory) {
        let history = ChartsHistory(points: ChartsFixture.steady)
        return (DayModel(day: day, history: history, deletions: ChartsDeletions(script: [.pending(localDeleted: 11)])), history)
    }

    @Test func aCompleteHubDayNamesTheDateAndClaimsNothingElse() async {
        let rig = make()
        await rig.model.load()
        let coverage = rig.model.coverage
        #expect(coverage.title == "Fri 13 Nov 2026")
        #expect(coverage.coverage == nil)
        #expect(!coverage.notFresh)
        #expect(coverage.exportNote?.hasPrefix("Shares the 11 points of this day") == true)
        #expect(coverage.deleteNote.contains("whole of Fri 13 Nov 2026"))
        #expect(coverage.deleteConfirmTitle == "Delete Fri 13 Nov 2026?")
        #expect(coverage.deleteConfirmMessage.contains("could not read"))
    }

    @Test func aSavedCopyAndPartialDayAreDescribedBeforeSharing() async {
        let rig = make()
        await rig.history.setOrigin(.cache, cause: .unreachable, partial: true)
        await rig.model.load()
        let coverage = rig.model.coverage
        #expect(coverage.notFresh)
        #expect(coverage.coverage?.contains("Only this phone's points, hub unreachable") == true)
        #expect(coverage.exportNote?.hasPrefix("Shares only the 11 points available here") == true)
        #expect(coverage.exportNote?.contains("may not hold the whole day") == true)
        #expect(coverage.deleteNote.contains("whole of"))
    }

    @Test func aFailedRefreshOverExistingDataCannotReadAsFresh() async {
        let rig = make()
        await rig.model.load()
        #expect(!rig.model.refreshFailed)
        await rig.history.setFailing(true)
        await rig.model.refresh()
        #expect(rig.model.phase == .ready)
        #expect(rig.model.refreshFailed)
        #expect(rig.model.coverage.notFresh)
        #expect(rig.model.coverage.coverage?.contains("latest refresh failed") == true)
        // A later good read clears it.
        await rig.history.setFailing(false)
        await rig.model.refresh()
        #expect(!rig.model.refreshFailed)
        #expect(rig.model.coverage.coverage == nil)
    }

    /// The count of covered points is kept with each read, so it follows a refresh that brings more of them.
    @Test func pointsCoveredByAnotherSourceAreCountedAtEachRead() async {
        let rig = make()
        let covered = [15.0, 25].map { ChartsFixture.point($0, east: $0 * 10, source: .gpx) }
        await rig.history.setPoints(ChartsFixture.steady + covered.prefix(1))
        await rig.model.load()
        #expect(rig.model.coverage.coverage == "1 point is not shown because another source covers it.")
        await rig.history.setPoints(ChartsFixture.steady + covered)
        await rig.model.refresh()
        #expect(rig.model.coverage.coverage == "2 points are not shown because another source covers them.")
    }

    @Test func anUnreadableDayStillSaysDeleteTakesTheWholeDate() async {
        let rig = make()
        await rig.history.setFailing(true)
        await rig.model.load()
        let coverage = rig.model.coverage
        #expect(rig.model.canDelete)
        #expect(coverage.coverage?.contains("could not be read") == true)
        #expect(coverage.exportNote == nil)
        #expect(coverage.deleteNote.contains("could not be read here"))
        #expect(coverage.deleteConfirmMessage.contains("could not read"))
    }

    @Test func zonesAreNamedAsFilteringTheExport() async {
        let rig = make()
        await rig.model.load()
        // The stub history always serves one zone circle.
        #expect(rig.model.coverage.exportNote?.contains("inside your zones") == true)
    }

    @Test func cancellingTheConfirmationLeavesTheDayIntact() async {
        let rig = make()
        await rig.model.load()
        rig.model.askToDelete()
        rig.model.cancelDelete()
        #expect(rig.model.deletion == .idle)
        #expect(rig.model.canDelete && rig.model.canExport)
        #expect(!rig.model.points.isEmpty)
    }
}
