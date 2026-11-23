import Foundation
import Observation
import TrackexCore
import TrackexImport
import TrackexStore
import UIKit

/// One line of the report: what an import read and what became of it.
struct ImportReportLine: Identifiable, Equatable {
    let id = UUID()
    var title: String
    /// Routes (Health) or points read.
    var read: Int
    var readUnit: String
    var kept: Int
    var droppedInZone: Int
    var droppedByTombstone: Int
    var duplicates: Int
    /// Entries or points left out because they were unusable or too inaccurate.
    var skipped: Int = 0
    /// Set when the import was cancelled: how much of it was imported before the cancel.
    var cancelledNote: String?
}

@MainActor
@Observable
final class ImportModel {
    private(set) var report: [ImportReportLine] = []
    /// One line per failure of the latest action; a later file never clears an earlier file's error.
    private(set) var errors: [String] = []
    private(set) var healthAsked: Bool
    private(set) var healthAvailable: Bool
    private(set) var healthNote: String?
    /// True once Health has handed over at least one workout route (by any trigger), so reading is known to
    /// work. A stored anchor alone does not prove it: an empty first query saves one too.
    var healthWorked: Bool { runtime.defaults.bool(forKey: DefaultsHealthState.workedKey) }

    // Health and GPX imports are independent: each has its own row, progress and Cancel.

    /// True while the screen's own Health import (button or onboarding) is in flight.
    private(set) var healthManual = false
    /// True while a Health import is in flight: the screen's own, or one started by launch or background
    /// delivery (shown from its start, so it can be cancelled before its first step).
    var healthRunning: Bool { healthManual || healthTracker.isActive }
    /// The Health buttons wait while either import runs: a new Health start clears the errors of the
    /// files still being imported otherwise.
    var healthBlocked: Bool { healthRunning || fileRunning || previews.healthBusy }
    /// The previews shown before a manual Health import and before picked files are imported.
    let previews = ImportPreviews()
    /// Progress of the Health run on screen; nil until its total is known.
    var healthProgress: HealthImportProgress? { healthTracker.shown }
    /// True from a tap on Cancel until the run it stopped has ended (after its current commit).
    var healthCancelling: Bool {
        guard let target = healthCancelTarget else { return false }
        return target == (healthTracker.run ?? 0)
    }

    /// The text of the GPX row while picked files are being imported; nil when none are.
    private(set) var fileText: String?
    var fileRunning: Bool { fileText != nil }
    /// Progress of the GPX file in flight (points committed of points parsed); nil until it is parsed.
    var fileProgress: GPXImportProgress? { fileTracker.shown }
    /// True from a tap on Cancel until the picked files have stopped (at the next track).
    private(set) var fileCancelling = false
    /// Note about files left unstarted by a cancel.
    private(set) var fileNote: String?
    /// The file button waits while files are read, previewed or imported.
    var filesBlocked: Bool { fileRunning || previews.filesBusy }

    /// Import runs that have ended: Health runs from any trigger (launch, background delivery, button) and
    /// file imports. The map reads the history again when this changes.
    var finishedRuns: Int { healthTracker.finishedRuns + fileTracker.finishedRuns + undoCount }

    /// The newest imports, each with "Undo import" (IMP-12); read on screen and after every import or undo.
    var runs: [ImportRun] = []
    /// Undos done in this process.
    var undoCount = 0
    /// Whether imports may run (DEC-055); read when the screen opens and after every gate answer.
    var zoneState: ZoneImportGate.State = .restoring
    /// What the latest undo did, or why it waited.
    var undoNote: String?

    private var healthTracker = HealthProgressTracker()
    /// The Health run on screen when Cancel was tapped; 0 when none had started (first-time setup).
    private var healthCancelTarget: Int?
    private var fileTracker = ImportRunTracker<GPXImportProgress>()
    private var fileRuns = 0
    private var fileTask: Task<Void, Never>?
    private var progressAttached = false

    let runtime: ImportRuntime

    init(runtime: ImportRuntime) {
        self.runtime = runtime
        healthAsked = runtime.access.asked
        healthAvailable = runtime.access.available
    }

    /// Installs the coordinator's progress handler; called before any run starts so the first run shows.
    func attachProgress() async {
        guard !progressAttached else { return }
        progressAttached = true
        await runtime.coordinator.setProgressHandler { [weak self] update in
            Task { @MainActor in self?.apply(update) }
        }
    }

    private func apply(_ update: HealthImportUpdate) {
        healthTracker.apply(update)
        // A cancelled run gets its report line here, whatever started it; the screen's own runs that
        // were not cancelled are reported by `importHealth`.
        if case let .imported(r) = update.outcome, r.cancelled {
            report.insert(healthLine(r), at: 0)
        }
    }

    /// Keeps the screen awake while the screen's own import runs, because a locked phone suspends it.
    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = healthManual || fileRunning || previews.healthChecking
            || previews.fileChecking != nil
    }

    /// Stops the Health import after its current route. What is already imported stays, and the report
    /// says how much that was; a later import carries on from there.
    func cancelHealth() {
        guard healthRunning, !healthCancelling else { return }
        // The cancel names the run on screen, so it never stops a newer run that started meanwhile.
        let run = healthTracker.run
        healthCancelTarget = run ?? 0
        let coordinator = runtime.coordinator
        Task { await coordinator.cancel(run: run) }
    }

    /// Stops the picked GPX files at the next track; the rest of the files are not started.
    func cancelFiles() {
        guard fileRunning, !fileCancelling else { return }
        fileCancelling = true
        fileTask?.cancel()
    }

    /// Onboarding: asks once, then previews the Health import.
    func allowHealthAndImport() async {
        guard !healthBlocked, await zonesReady() else { return }
        errors = []
        healthNote = nil
        do {
            try await runtime.access.requestOnce()
        } catch {
            errors.append("Health access could not be requested: \(error.localizedDescription)")
            return
        }
        healthAsked = runtime.access.asked
        await previewHealth()
    }

    /// The screen's button: reads what a Health import would add now and shows it for Import or Cancel.
    /// Nothing is written and the Health anchor does not move. Before Health importing is confirmed an
    /// empty preview is shown too, so its Import can turn on background import.
    func previewHealth() async {
        guard !healthBlocked, await zonesReady() else { return }
        errors = []
        healthNote = nil
        guard let previewer = runtime.previewer else { return errors.append(Self.noPreviewError) }
        UIApplication.shared.isIdleTimerDisabled = true  // while Health is read, as during an import
        defer { updateIdleTimer() }
        let offerEmpty = !runtime.healthConfirmed
        switch await previews.readHealth(runtime.importer, previewer: previewer, offerEmpty: offerEmpty) {
        case .ready: break
        case .empty: healthNote = healthWorked ? "No new workout routes since the last import." : Self.noRoutesNote
        case .cancelled: healthNote = Self.cancelledPreviewNote
        case .locked: healthNote = "Health is locked. Unlock the phone and try again."
        case let .failed(message): errors.append("Health could not be read: \(message)")
        }
    }

    /// Cancel on the Health preview (or while it is read): nothing was written, nothing is imported.
    func cancelHealthPreview() {
        if previews.cancelHealth() { healthNote = Self.cancelledPreviewNote }
    }

    /// Import on the Health preview: imports exactly the previewed routes. While another import runs the
    /// preview stays for a later Import and nothing is recorded.
    func confirmHealthPreview() async {
        guard await zonesReady() else { return }
        let busy = healthRunning || fileRunning
        guard let plan = previews.takeHealth(blocked: busy) else {
            if busy, previews.health != nil {
                healthNote = "Another import is in progress. Tap Import again when it has finished."
            }
            return
        }
        await importHealth(plan)
    }

    private static let cancelledPreviewNote = "Cancelled. Nothing was imported."
    private static let noPreviewError = "Imports need a preview first, and this build cannot make one."
    private static let noRoutesNote = "No workout routes found. If you expected some, check that Trackex can read "
        + "them in Settings > Health > Data Access & Devices > Trackex."

    /// Runs the confirmed preview's routes. When the run starts the confirmation is recorded and background
    /// delivery registered (once per process), so a run that never starts leaves both untouched.
    private func importHealth(_ plan: HealthImportPlan) async {
        guard !(healthRunning || fileRunning) else { return }
        errors = []
        healthNote = nil
        healthManual = true
        healthCancelTarget = nil
        updateIdleTimer()
        defer {
            healthManual = false
            healthCancelTarget = nil
            updateIdleTimer()
        }
        await attachProgress()
        let coordinator = runtime.coordinator
        let confirmation = runtime.confirmation
        let outcome = await coordinator.run(confirmed: plan) {
            confirmation.confirm()
            Task { await coordinator.registerBackgroundDelivery() }
        }
        switch outcome {
        case let .imported(r) where r.cancelled:
            // A run that started reports through `apply`; this one was stopped before reading anything.
            healthNote = r.routesSeen == 0 ? "Cancelled before any workout routes were read." : nil
        case let .imported(r):
            if r.routesImported > 0 {
                report.insert(healthLine(r), at: 0)
                runtime.defaults.set(true, forKey: DefaultsHealthState.workedKey)
            }
            if r.routesAlreadyImported > 0 {
                healthNote = Self.alreadyImportedNote(r)
            } else if r.routesSeen == 0 {
                healthNote = "Background import is on. New workout routes are added as Health records them."
            }
        case let .deferred(r):
            healthNote = "Health is locked or already importing. It will import when the phone is unlocked."
            if r.routesImported > 0 { report.insert(healthLine(r), at: 0) }
        case let .failed(message, r):
            errors.append("Health import failed: \(message)")
            if r.routesImported > 0 { report.insert(healthLine(r), at: 0) }
        }
    }

    /// Previewed routes a background import took first: skipped here, and said so.
    private static func alreadyImportedNote(_ r: HealthImportReport) -> String {
        let n = r.routesAlreadyImported
        if n == r.routesSeen {
            return n == 1 ? "The previewed route had already been imported in the background."
                : "All \(n) previewed routes had already been imported in the background."
        }
        return "\(n) of the \(r.routesSeen) previewed routes had already been imported in the background, "
            + "so they were skipped."
    }

    private func healthLine(_ r: HealthImportReport) -> ImportReportLine {
        var line = ImportReportLine(
            title: "Health", read: r.routesImported, readUnit: "routes", kept: r.stored,
            droppedInZone: r.droppedInZone, droppedByTombstone: r.droppedByTombstone, duplicates: r.duplicates,
            skipped: r.skipped)
        if r.cancelled {
            let total = r.routesSeen - r.routesAlreadyImported
            line.cancelledNote = "Cancelled: \(r.routesImported) of \(total) routes were imported first. "
                + "The rest is imported next time."
        }
        return line
    }
}

/// The GPX files: preview, Import and Cancel.
extension ImportModel {
    /// Reads and previews the picked files as one task that `cancelFilePreview()` can stop; the previews
    /// wait for Import or Cancel and nothing is written before Import.
    func startFileSelection(_ result: Result<[URL], Error>) {
        guard !filesBlocked, zonesSettled else { return }
        errors = []
        fileNote = nil
        let urls: [URL]
        switch result {
        case let .success(picked): urls = picked
        case let .failure(failure):
            errors.append("The file could not be opened: \(failure.localizedDescription)")
            return
        }
        guard let previewer = runtime.previewer else { return errors.append(Self.noPreviewError) }
        previews.startFiles(
            urls, sink: runtime.sink, previewer: previewer,
            failed: { [weak self] in self?.errors.append($0) },
            finished: { [weak self] cancelled in
                if cancelled { self?.fileNote = Self.cancelledPreviewNote }
                self?.updateIdleTimer()
            })
        updateIdleTimer()
    }

    /// Cancel on the file previews (or while they are read): the parsed files are dropped, nothing written.
    func cancelFilePreview() {
        if previews.cancelFiles() { fileNote = Self.cancelledPreviewNote }
    }

    /// Import on the file previews: commits exactly the previewed files.
    func confirmFilePreview() {
        guard zonesSettled else { return }
        guard let previewer = runtime.previewer else { return errors.append(Self.noPreviewError) }
        let plans = previews.takeFiles()
        guard !plans.isEmpty else { return }
        startImport(plans, previewer: previewer)
    }

    /// Imports the plans in order as one task that `cancelFiles()` can stop, and stops at the first file that
    /// does not go in whole (`GPXImportQueue`). When the zones or deletions changed since the preview, the file
    /// in hand and the files after it are previewed again and shown for a second confirmation instead of being
    /// committed under counts the owner did not see; after a failure the files after it are not started.
    private func startImport(_ plans: [GPXImportPlan], previewer: any ImportPreviewing) {
        guard !fileRunning else { return }
        fileCancelling = false
        fileText = "Importing files"
        updateIdleTimer()
        fileTask = Task {
            let result = await GPXImportQueue.run(plans.map(\.fileID)) { index in
                await importFile(plans[index], previewer: previewer)
            }
            fileText = nil
            fileCancelling = false
            if let index = result.stoppedAt {
                fileNote = Self.stopNote(result, file: plans[index].fileID)
                if result.stop == .stale { previewAgain(Array(plans[index...]), previewer: previewer) }
            }
            updateIdleTimer()
            await refreshRuns()
        }
    }

    /// What the run's stop means for the files: which went in, and which were not started.
    private static func stopNote(_ result: GPXQueueResult, file: String) -> String? {
        let n = result.notStarted
        let rest = n == 0 ? "" : " \(n) later file\(n == 1 ? " was" : "s were") not started."
        let done = result.imported.isEmpty ? "" : " Imported in full: \(result.imported.joined(separator: ", "))."
        switch result.stop {
        case .cancelled?: return n == 0 ? nil : "Cancelled:\(rest)\(done)"
        case .failed?: return "\(file) could not be imported.\(rest)\(done)"
        case .stale?: return "Zones or deletions changed since the preview. Check the new counts and import again.\(done)"
        default: return nil
        }
    }

    /// Shows `stale` again, previewed under the zones and deletions in force now, for a second Import.
    private func previewAgain(_ stale: [GPXImportPlan], previewer: any ImportPreviewing) {
        previews.refreshFiles(
            stale, sink: runtime.sink, previewer: previewer,
            failed: { [weak self] in self?.errors.append("The files could not be checked again: \($0)") },
            finished: { [weak self] cancelled in
                if cancelled { self?.fileNote = Self.cancelledPreviewNote }
                self?.updateIdleTimer()
            })
    }

    /// Commits one plan through a sink of its own, so the file is one import run that can be undone.
    private func importFile(_ plan: GPXImportPlan, previewer: any ImportPreviewing) async -> GPXFileOutcome {
        fileText = "Importing \(plan.fileID)"
        fileRuns += 1
        let run = fileRuns
        fileTracker.start(run)
        defer { fileTracker.finish(run) }
        let sink = runtime.recorder?.importSink(.gpx, title: plan.fileID) ?? runtime.sink
        let importer = GPXImporter(sink: sink)
        let progress: @Sendable (GPXImportProgress) -> Void = { [weak self] step in
            Task { @MainActor [weak self] in self?.fileTracker.progress(run, step) }
        }
        var outcome = GPXFileOutcome.imported
        do {
            let s = try await importer.importPlan(plan, checkingWith: previewer, progress: progress)
            let current = !s.rulesChanged
            if s.rulesChanged {
                outcome = .stale
            } else if s.cancelled {
                outcome = .cancelled
            }
            if s.tracksImported > 0 || current {
                var line = ImportReportLine(
                    title: plan.fileID, read: s.parsedPoints, readUnit: "points", kept: s.receipt.stored,
                    droppedInZone: s.receipt.droppedInZone, droppedByTombstone: s.receipt.droppedByTombstone,
                    duplicates: s.receipt.duplicates, skipped: s.skippedPoints)
                if s.cancelled {
                    line.cancelledNote = "Cancelled: \(s.tracksImported) of \(s.tracks) tracks were imported first. "
                        + "Importing the file again adds the rest."
                } else if s.rulesChanged {
                    line.cancelledNote = "Stopped: \(s.tracksImported) of \(s.tracks) tracks were imported first, "
                        + "before the zones or deletions changed. The rest is shown again below."
                }
                report.insert(line, at: 0)
            }
        } catch {
            errors.append("\(plan.fileID): \(error.localizedDescription)")
            outcome = .failed
        }
        // Points committed before a failure stay, so ask for the upload either way: once per file.
        runtime.requestUpload()
        return outcome
    }
}
