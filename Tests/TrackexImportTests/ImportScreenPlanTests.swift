import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

@Suite struct ImportScreenPlanTests {
    @Test func openedAtAnUnsettledTaskTheReasonIsShownNotTheDisabledButton() {
        #expect(ImportScreenPlan.scrollTarget(wants: .files, zonesSettled: false) == .zoneGate)
        #expect(ImportScreenPlan.scrollTarget(wants: .health, zonesSettled: false) == .zoneGate)
        #expect(ImportScreenPlan.scrollTarget(wants: .files, zonesSettled: true) == .files)
        #expect(ImportScreenPlan.scrollTarget(wants: .health, zonesSettled: true) == .health)
        #expect(ImportScreenPlan.scrollTarget(wants: nil, zonesSettled: false) == nil)
    }

    @Test func resolvingZonesReturnsToTheIntendedTaskOnce() {
        #expect(ImportScreenPlan.returnTarget(wants: .files, wasSettled: false, nowSettled: true) == .files)
        #expect(ImportScreenPlan.returnTarget(wants: .health, wasSettled: false, nowSettled: true) == .health)
        #expect(ImportScreenPlan.returnTarget(wants: .files, wasSettled: true, nowSettled: true) == nil)
        #expect(ImportScreenPlan.returnTarget(wants: .files, wasSettled: false, nowSettled: false) == nil)
        #expect(ImportScreenPlan.returnTarget(wants: nil, wasSettled: false, nowSettled: true) == nil)
    }

    @Test func aBlockedTaskExplainsItselfInPlace() {
        let files = ImportScreenPlan.blockedNote(for: .files, zonesSettled: false)
        #expect(files?.contains("Importing files waits until your zones are restored or added") == true)
        #expect(ImportScreenPlan.blockedNote(for: .health, zonesSettled: false)?.hasPrefix("Importing from Health") == true)
        #expect(ImportScreenPlan.blockedNote(for: .files, zonesSettled: true) == nil)
        #expect(ImportScreenPlan.blockedNote(for: .files, zonesSettled: true, sample: true)?.contains("sample data") == true)
    }

    @Test func aResultIsOneHeadlineWithItsCountsBehindIt() {
        let result = ImportResultSummary(
            title: "walk.gpx", readUnit: "points", read: 147, kept: 100, droppedInZone: 10, droppedByTombstone: 5,
            duplicates: 12, overlapping: 20, skipped: 3)
        #expect(result.headline == "100 points added, 50 left out")
        #expect(result.counts.map(\.title) == [
            "Read (points)", "Kept", "Dropped in zones", "Dropped by deletions", "Duplicates",
            "Overlaps a route you already have", "Skipped (unusable or inaccurate)"
        ])
        let partial = ImportResultSummary(
            title: "b.gpx", readUnit: "points", read: 1, kept: 1, droppedInZone: 0, droppedByTombstone: 0, duplicates: 0,
            partialNote: "Cancelled: 1 of 3 tracks were imported first.")
        #expect(partial.headline == "1 point added, stopped early")
        #expect(partial.counts.count == 5, "no skipped line without skipped points")
    }

    @Test func theReportKeepsOnlyTheNewestResultsAndSplitsOutTheLatest() {
        let many = Array(0..<(ImportReportWindow.limit + 15))
        let kept = ImportReportWindow.trimmed(many)
        #expect(kept.count == ImportReportWindow.limit && kept.first == 0)
        #expect(ImportReportWindow.trimmed([1, 2]) == [1, 2])
        let split = ImportReportWindow.split([9, 8, 7])
        #expect(split.latest == 9 && split.earlier == [8, 7])
        #expect(ImportReportWindow.split([Int]()).latest == nil)
    }

    private func run(hubUndo: ImportRun.HubUndo?) -> ImportRun {
        ImportRun(
            id: 1, source: .gpx, title: "walk.gpx", created: Date(timeIntervalSince1970: 0),
            firstDay: LocalDay(year: 2026, month: 5, day: 1)!, lastDay: LocalDay(year: 2026, month: 5, day: 1)!,
            pointCount: 3, undone: hubUndo == nil ? nil : Date(timeIntervalSince1970: 1), hubUndo: hubUndo)
    }

    @Test func anIdleScreenWithNothingWaitingLooksSlowly() {
        let idle = ImportRefreshPolicy.seconds(importActive: false, runs: [run(hubUndo: nil), run(hubUndo: .done)], zonesSettled: true)
        #expect(idle == ImportRefreshPolicy.idleSeconds && idle > ImportRefreshPolicy.activeSeconds)
    }

    @Test func workInFlightAnUndoWaitingOrAnOpenGateLooksQuickly() {
        let active = ImportRefreshPolicy.activeSeconds
        #expect(ImportRefreshPolicy.seconds(importActive: true, runs: [], zonesSettled: true) == active)
        #expect(ImportRefreshPolicy.seconds(importActive: false, runs: [run(hubUndo: .pending)], zonesSettled: true) == active)
        #expect(ImportRefreshPolicy.seconds(importActive: false, runs: [], zonesSettled: false) == active)
        #expect(ImportRefreshPolicy.seconds(importActive: false, runs: [run(hubUndo: .refused("x"))], zonesSettled: true)
            == ImportRefreshPolicy.idleSeconds)
    }

    @Test func thePhoneMaySleepOnceNothingIsRunningCheckedOrUndone() {
        func awake(filesImporting: Bool = false, healthChecking: Bool = false, undoing: Bool = false) -> Bool {
            ImportWakePolicy.keepsAwake(
                healthImporting: false, filesImporting: filesImporting, healthChecking: healthChecking, filesChecking: false,
                undoing: undoing)
        }
        #expect(!awake())
        #expect(awake(filesImporting: true))
        #expect(awake(healthChecking: true))
        #expect(awake(undoing: true))
    }
}
