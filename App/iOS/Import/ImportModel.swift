import Foundation
import Observation
import TrackexCore
import TrackexImport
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
    var healthBlocked: Bool { healthRunning || fileRunning }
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

    /// Import runs that have ended: Health runs from any trigger (launch, background delivery, button) and
    /// file imports. The map reads the history again when this changes.
    var finishedRuns: Int { healthTracker.finishedRuns + fileTracker.finishedRuns }

    private var healthTracker = HealthProgressTracker()
    /// The Health run on screen when Cancel was tapped; 0 when none had started (first-time setup).
    private var healthCancelTarget: Int?
    private var fileTracker = ImportRunTracker<GPXImportProgress>()
    private var fileRuns = 0
    private var fileTask: Task<Void, Never>?
    private var progressAttached = false

    private let runtime: ImportRuntime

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
        UIApplication.shared.isIdleTimerDisabled = healthManual || fileRunning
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

    /// Onboarding and the screen's button: asks once, then imports every Health route.
    func allowHealthAndImport() async {
        guard !healthBlocked else { return }
        errors = []
        healthNote = nil
        let askedBefore = runtime.access.asked
        do {
            try await runtime.access.requestOnce()
        } catch {
            errors.append("Health access could not be requested: \(error.localizedDescription)")
            return
        }
        healthAsked = runtime.access.asked
        // The first grant in this process also registers background delivery, which launch skipped.
        await importHealth(firstRun: healthAsked && !askedBefore)
    }

    func importHealth(firstRun: Bool = false) async {
        guard !healthBlocked else { return }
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
        let outcome = firstRun ? await runtime.coordinator.launch() : await runtime.coordinator.run(.manual)
        switch outcome {
        case let .imported(r) where r.cancelled:
            // A run that started reports through `apply`; this one was stopped before reading anything.
            healthNote = r.routesSeen == 0 ? "Cancelled before any workout routes were read." : nil
        case let .imported(r):
            report.insert(healthLine(r), at: 0)
            if r.routesSeen > 0 {
                runtime.defaults.set(true, forKey: DefaultsHealthState.workedKey)
            } else if healthWorked {
                healthNote = "No new workout routes since the last import."
            } else {
                healthNote = "No workout routes found. If you expected some, check that Trackex can read them in "
                    + "Settings > Health > Data Access & Devices > Trackex."
            }
        case let .deferred(r):
            healthNote = "Health is locked or already importing. It will import when the phone is unlocked."
            if r.routesImported > 0 { report.insert(healthLine(r), at: 0) }
        case let .failed(message, r):
            errors.append("Health import failed: \(message)")
            if r.routesImported > 0 { report.insert(healthLine(r), at: 0) }
        }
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

    /// Starts the import of the picked files as one task that `cancelFiles()` can stop.
    func startFileSelection(_ result: Result<[URL], Error>) {
        guard !fileRunning else { return }
        errors = []
        fileNote = nil
        fileCancelling = false
        fileText = "Importing files"
        updateIdleTimer()
        fileTask = Task {
            await fileSelection(result)
            fileText = nil
            fileCancelling = false
            updateIdleTimer()
        }
    }

    private func fileSelection(_ result: Result<[URL], Error>) async {
        switch result {
        case let .success(urls):
            for (index, url) in urls.enumerated() {
                if Task.isCancelled {
                    let left = urls.count - index
                    fileNote = "Cancelled: \(left) file\(left == 1 ? " was" : "s were") not started."
                    break
                }
                await importFile(at: url)
            }
        case let .failure(failure):
            errors.append("The file could not be opened: \(failure.localizedDescription)")
        }
    }

    private func importFile(at url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        fileText = "Importing \(url.lastPathComponent)"
        fileRuns += 1
        let run = fileRuns
        fileTracker.start(run)
        defer { fileTracker.finish(run) }
        do {
            let s = try await GPXImporter(sink: runtime.sink).importFile(
                at: url, fileID: url.lastPathComponent
            ) { [weak self] step in Task { @MainActor [weak self] in self?.fileTracker.progress(run, step) } }
            var line = ImportReportLine(
                title: url.lastPathComponent, read: s.parsedPoints, readUnit: "points", kept: s.receipt.stored,
                droppedInZone: s.receipt.droppedInZone, droppedByTombstone: s.receipt.droppedByTombstone,
                duplicates: s.receipt.duplicates, skipped: s.skippedPoints)
            if s.cancelled {
                line.cancelledNote = "Cancelled: \(s.tracksImported) of \(s.tracks) tracks were imported first. "
                    + "Importing the file again adds the rest."
            }
            report.insert(line, at: 0)
        } catch {
            errors.append("\(url.lastPathComponent): \(error.localizedDescription)")
        }
        // Points committed before a failure stay, so ask for the upload either way: once per file.
        runtime.requestUpload()
    }
}
