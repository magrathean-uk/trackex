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

/// What a tap on Import commits, and the refresh pace while a preview waits.
@MainActor @Suite struct ImportConfirmationTests {
    /// Reads one synthetic file into `previews` and returns once its preview is shown.
    private func preview(_ name: String, in directory: TempDirectory, store: PhoneStore, previews: ImportPreviews) async throws {
        let url = directory.url.appendingPathComponent(name)
        try syntheticGPX([(march1, 4)]).write(to: url)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            previews.startFiles(
                [url], sink: store.pointSink, previewer: store.pointSink, failed: { _ in }, finished: { _ in done.resume() })
        }
    }

    @Test func aFileSwappedInWhileTheChecksWaitIsNotImported() async throws {
        let store = try PhoneStore.inMemory()
        let directory = try TempDirectory()
        let previews = ImportPreviews()
        try await preview("a.gpx", in: directory, store: store, previews: previews)
        let entered = Latch()
        let release = Latch()
        var commits = 0
        let confirmation = ImportConfirmation.files(
            previews,
            ready: {
                entered.open()
                await release.wait()
                return true
            },
            commit: { commits += 1 })
        await entered.wait()
        _ = previews.cancelFiles()
        try await preview("b.gpx", in: directory, store: store, previews: previews)
        release.open()
        await confirmation.value
        #expect(commits == 0, "b.gpx was never confirmed")
        #expect(previews.files.map(\.title) == ["b.gpx"])
    }

    @Test func theConfirmedFilesAreImportedOnlyWhenTheChecksPass() async throws {
        let store = try PhoneStore.inMemory()
        let directory = try TempDirectory()
        let previews = ImportPreviews()
        try await preview("a.gpx", in: directory, store: store, previews: previews)
        var commits = 0
        await ImportConfirmation.files(previews, ready: { false }, commit: { commits += 1 }).value
        #expect(commits == 0)
        await ImportConfirmation.files(previews, ready: { true }, commit: { commits += 1 }).value
        #expect(commits == 1)
    }

    @Test func aHealthPreviewCancelledWhileTheChecksWaitIsNotReplaced() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute(count: 6))
        let importer = makeImporter(health, store)
        let previews = ImportPreviews()
        #expect(await previews.readHealth(importer, previewer: store.pointSink) == .ready)
        let entered = Latch()
        let release = Latch()
        var commits = 0
        let confirmation = ImportConfirmation.health(
            previews,
            ready: {
                entered.open()
                await release.wait()
                return true
            },
            commit: { commits += 1 })
        await entered.wait()
        _ = previews.cancelHealth()
        health.save(UUID(), healthRoute(count: 8))
        #expect(await previews.readHealth(importer, previewer: store.pointSink) == .ready)
        release.open()
        await confirmation.value
        #expect(commits == 0)
        #expect(previews.health?.routeIDs.count == 2)
    }

    @Test func aShownPreviewIsNotWorkButAReadInHandIs() async throws {
        let store = try PhoneStore.inMemory()
        let directory = try TempDirectory()
        let previews = ImportPreviews()
        func working() -> Bool {
            ImportRefreshPolicy.isWorking(healthImporting: false, filesImporting: false, undoing: false, previews: previews)
        }
        try await preview("a.gpx", in: directory, store: store, previews: previews)
        #expect(previews.filesBusy && !working())
        #expect(ImportRefreshPolicy.seconds(importActive: working(), runs: [], zonesSettled: true) == ImportRefreshPolicy.idleSeconds)
        _ = previews.cancelFiles()

        let previewer = HeldPreviewer(store.pointSink)
        let finished = Latch()
        previews.startFiles(
            [directory.url.appendingPathComponent("a.gpx")], sink: store.pointSink, previewer: previewer,
            failed: { _ in }, finished: { _ in finished.open() })
        await previewer.entered.wait()
        #expect(working())
        previewer.release.open()
        await finished.wait()
        #expect(!working())
        #expect(ImportRefreshPolicy.isWorking(healthImporting: false, filesImporting: false, undoing: true, previews: previews))
    }
}

/// Recent imports beyond the first page.
@MainActor @Suite struct ImportRunHistoryTests {
    private final class Recorder: ImportRecording, @unchecked Sendable {
        var fails = false
        private(set) var limits: [Int] = []
        /// Newest first: run 1001 down to run 1.
        private let all: [ImportRun] = (1...1_001).reversed().map { id in
            ImportRun(
                id: Int64(id), source: .gpx, title: "walk.gpx", created: Date(timeIntervalSince1970: 0),
                firstDay: LocalDay(year: 2026, month: 5, day: 1)!, lastDay: LocalDay(year: 2026, month: 5, day: 1)!,
                pointCount: 1, undone: nil, hubUndo: nil)
        }

        func importSink(_ source: PointSource, title: String) -> any PointSink { fatalError("not used") }
        func undoImport(_ id: Int64) async throws -> Int { 0 }
        func importRuns(limit: Int) async throws -> [ImportRun] {
            limits.append(limit)
            if fails { throw CancellationError() }
            return Array(all.prefix(limit))
        }
    }

    @Test func theOldestOfMoreThanAThousandRunsIsReachedPageByPage() async {
        let recorder = Recorder()
        let history = ImportRunHistory()
        await history.refresh(from: recorder)
        #expect(history.listed.count == ImportRunHistory.firstCount && history.hasOlder)
        for _ in 0..<20 where history.hasOlder { await history.showMore(from: recorder) }
        #expect(history.listed.count == 1_001 && history.listed.last?.id == 1)
        #expect(!history.hasOlder)
        await history.refresh(from: recorder)
        #expect(history.listed.last?.id == 1, "a later refresh keeps the pages")
    }

    @Test func aFailedPageCanBeAskedForAgain() async {
        let recorder = Recorder()
        let history = ImportRunHistory()
        await history.refresh(from: recorder)
        recorder.fails = true
        await history.showMore(from: recorder)
        #expect(history.olderFailed && history.hasOlder)
        #expect(history.listed.count == ImportRunHistory.firstCount)
        recorder.fails = false
        await history.refresh(from: recorder)
        #expect(recorder.limits.last == ImportRunHistory.firstCount + 1, "the failed page was not taken as shown")
        await history.showMore(from: recorder)
        #expect(!history.olderFailed)
        #expect(history.listed.count == ImportRunHistory.firstCount + ImportRunHistory.pageCount)
    }
}
