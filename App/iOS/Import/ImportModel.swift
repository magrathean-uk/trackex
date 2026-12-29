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
    /// Points left out because another recording of the same trip is held already.
    var overlapping: Int = 0
    /// Entries or points left out because they were unusable or too inaccurate.
    var skipped: Int = 0
    /// Set when the import was cancelled: how much of it was imported before the cancel.
    var cancelledNote: String?
}

@MainActor
@Observable
final class ImportModel {
    /// Newest first, and bounded (`ImportReportWindow`): the screen never holds more than its window of results.
    var report: [ImportReportLine] = []
    /// One line per failure of the latest action; a later file never clears an earlier file's error.
    var errors: [String] = []
    private(set) var healthAsked: Bool
    private(set) var healthAvailable: Bool
    private(set) var healthNote: String?
    /// True once Health has handed over at least one workout route (by any trigger), so reading is known to
    /// work. A stored anchor alone does not prove it: an empty first query saves one too.
    var healthWorked: Bool { runtime.defaults.bool(forKey: HealthImportState.workedKey) }

    /// How the imports Health starts by itself stand: this screen's runs report themselves, the others only here.
    var automatic = HealthAutomaticImport()
    /// How the latest Health import ended or why none started, for first run; nil while there is nothing to say.
    var healthEnd: HealthImportEnd?

    // Health and GPX imports are independent: each has its own row, progress and Cancel.

    /// True while the screen's own Health import (button or onboarding) is in flight.
    private(set) var healthManual = false
    /// True while a Health import is in flight: the screen's own, or one started by launch or background
    /// delivery (shown from its start, so it can be cancelled before its first step).
    var healthRunning: Bool { healthManual || healthTracker.isActive }
    /// The Health buttons wait while either import runs, because a new Health start clears the errors of the
    /// files still being imported otherwise, and while an import is being undone.
    var healthBlocked: Bool { healthRunning || fileRunning || undoRunning || previews.healthBusy }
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
    var fileText: String?
    var fileRunning: Bool { fileText != nil }
    /// Progress of the GPX file in flight (points committed of points parsed); nil until it is parsed.
    var fileProgress: GPXImportProgress? { fileTracker.shown }
    /// True from a tap on Cancel until the picked files have stopped (after the block of points in hand).
    var fileCancelling = false
    /// Note about files left unstarted by a cancel.
    var fileNote: String?
    /// The file button waits while files are read, previewed or imported, and while an import is being undone.
    var filesBlocked: Bool { fileRunning || undoRunning || previews.filesBusy }

    /// Import runs that have ended: Health runs from any trigger (launch, background delivery, button) and
    /// file imports. The map reads the history again when this changes.
    var finishedRuns: Int { healthTracker.finishedRuns + fileTracker.finishedRuns + undoCount }

    /// The newest imports, each with "Undo import" (IMP-12); read on screen and after every import or undo.
    let history = ImportRunHistory()
    /// Undos done in this process.
    var undoCount = 0
    /// Whether imports may run (DEC-055); read when the screen opens and after every gate answer.
    var zoneState: ZoneImportGate.State = .restoring
    /// Which runs are being undone now, and why an undo of one run failed or waited (#309). Held per run, so a
    /// note never shows on another run and a second tap cannot start a competing undo.
    var undoGuard = ImportUndoGuard()

    private var healthTracker = HealthProgressTracker()
    /// The Health run on screen when Cancel was tapped; 0 when none had started (first-time setup).
    private var healthCancelTarget: Int?
    var fileTracker = ImportRunTracker<GPXImportProgress>()
    var fileRuns = 0
    var fileTask: Task<Void, Never>?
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
        // were not cancelled are reported by `importHealth`. One stopped before it knew its routes has no line.
        if case let .imported(r) = update.outcome, r.cancelled, r.routesSeen > 0 {
            addReport(healthLine(r))
        }
        if let outcome = update.outcome {
            automatic.apply(outcome)
            // The screen's own run sets this itself, once it has shown its result.
            if !healthManual { healthEnd = HealthImportEnd(outcome) }
        }
    }

    /// Keeps the screen awake while the screen's own import or an undo runs, because a locked phone suspends it.
    func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = ImportWakePolicy.keepsAwake(
            healthImporting: healthManual, filesImporting: fileRunning, healthChecking: previews.healthChecking,
            filesChecking: previews.fileChecking != nil, undoing: undoRunning)
    }

    /// Whether Health is asked to report new routes; read while the screen is open.
    func refreshHealthDelivery() async {
        let delivers = await runtime.coordinator.deliversInBackground
        if automatic.delivers != delivers { automatic.delivers = delivers }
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

    /// Stops the picked GPX files after the block of points in hand; the rest of the files are not started.
    func cancelFiles() {
        guard fileRunning, !fileCancelling else { return }
        fileCancelling = true
        fileTask?.cancel()
    }

    func stop() async {
        _ = previews.cancelHealth()
        cancelFilePreview()
        fileTask?.cancel()
        await fileTask?.value
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// Onboarding: asks once, then previews the Health import.
    func allowHealthAndImport() async {
        healthEnd = .notStarted
        guard !refusedForSample(), !healthBlocked, await zonesReady() else { return }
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
        healthEnd = .notStarted
        guard !refusedForSample(), !healthBlocked, await zonesReady() else { return }
        errors = []
        healthNote = nil
        guard let previewer = runtime.previewer else { return errors.append(Self.noPreviewError) }
        UIApplication.shared.isIdleTimerDisabled = true  // while Health is read, as during an import
        defer { updateIdleTimer() }
        let offerEmpty = !runtime.healthConfirmed
        switch await previews.readHealth(runtime.importer, previewer: previewer, offerEmpty: offerEmpty) {
        case .ready: break
        case .empty:
            healthNote = healthWorked ? "No new workout routes since the last import." : Self.noRoutesNote
            healthEnd = .imported
            // Only a confirmed import gets here; a delivery that failed or ended is asked for again.
            let coordinator = runtime.coordinator
            Task { await coordinator.registerBackgroundDelivery() }
        case .cancelled: healthNote = Self.cancelledPreviewNote
        case .locked:
            healthNote = "Health is locked. Unlock the phone and try again."
            // Once confirmed, an import runs by itself as soon as the phone is unlocked.
            if runtime.healthConfirmed { healthEnd = .waitsForUnlock }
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
        await ImportConfirmation.health(
            previews,
            ready: {
                guard !self.refusedForSample() else { return false }
                return await self.zonesReady()
            },
            commit: { await self.importConfirmedHealth() }
        ).value
    }

    private func importConfirmedHealth() async {
        guard !refusedForSample() else { return }
        let busy = healthRunning || fileRunning || undoRunning
        guard let plan = previews.takeHealth(blocked: busy) else {
            if busy, previews.health != nil {
                healthNote = undoRunning ? Self.undoRunningNote : "Another import is in progress."
            }
            return
        }
        await importHealth(plan)
    }

    static let cancelledPreviewNote = "Cancelled. Nothing was imported."
    static let undoRunningNote = "An import is being undone. Choose Import again when that has finished."
    static let noPreviewError = "Imports need a preview first, and this build cannot make one."
    static let sampleError = "Imports are off while sample data is shown. Connect your own hub first."

    /// Every import can be undone, so it starts only when the paired hub can undo it (#217).
    func hubCanUndo() async -> Bool {
        guard let message = await runtime.undoGate.check().message else { return true }
        errors = [message]
        return false
    }

    /// Sample data (item 12G): every import entry refuses, before anything is read or written.
    func refusedForSample() -> Bool {
        if runtime.stopped { return true }
        guard runtime.sampleOn else { return false }
        errors = [Self.sampleError]
        return true
    }
    private static let noRoutesNote = "No workout routes found. If you expected some, check that Trackex can read "
        + "them in Settings > Health > Data Access & Devices > Trackex."

    /// Runs the confirmed preview's routes. When the run starts the confirmation is recorded and background
    /// delivery registered (once per process), so a run that never starts leaves both untouched.
    private func importHealth(_ plan: HealthImportPlan) async {
        guard !(healthRunning || fileRunning || undoRunning) else { return }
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
        // Cancel can be tapped while the progress hook is attached, before the coordinator has a run to stop.
        if healthCancelTarget != nil {
            healthNote = "Cancelled before any workout routes were read."
            return
        }
        let coordinator = runtime.coordinator
        let confirmation = runtime.confirmation
        let outcome = await coordinator.run(confirmed: plan) {
            confirmation.confirm()
            Task { await coordinator.registerBackgroundDelivery() }
        }
        guard !runtime.stopped else { return }
        healthEnd = HealthImportEnd(outcome)
        switch outcome {
        case let .imported(r) where r.cancelled:
            // A run that started reports through `apply`; this one was stopped before reading anything.
            healthNote = r.routesSeen == 0 ? "Cancelled before any workout routes were read." : nil
        case let .imported(r):
            if r.routesImported > 0 {
                addReport(healthLine(r))
                runtime.defaults.set(true, forKey: HealthImportState.workedKey)
            }
            healthNote = Self.healthNote(after: r)
        case let .deferred(r):
            healthNote = HealthAutomaticImport.deferredNote(r)
            if r.routesImported > 0 { addReport(healthLine(r)) }
        case let .failed(message, r):
            errors.append("Health import failed: \(message)")
            if r.routesImported > 0 { addReport(healthLine(r)) }
        }
    }
}
