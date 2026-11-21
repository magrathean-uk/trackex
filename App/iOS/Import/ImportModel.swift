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
    enum Phase: Equatable {
        case idle
        case running(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var report: [ImportReportLine] = []
    /// One line per failure of the latest action; a later file never clears an earlier file's error.
    private(set) var errors: [String] = []
    private(set) var healthAsked: Bool
    private(set) var healthAvailable: Bool
    private(set) var healthNote: String?
    /// True once Health has handed over at least one workout route (by any trigger), so reading is known to
    /// work. A stored anchor alone does not prove it: an empty first query saves one too.
    var healthWorked: Bool { runtime.defaults.bool(forKey: DefaultsHealthState.workedKey) }
    /// Progress of the Health run in flight (any trigger); nil when none is running.
    var healthProgress: HealthImportProgress? { tracker.shown }
    /// Progress of the GPX file in flight (points committed of points parsed); nil while the file is being
    /// read and parsed, when the total is not yet known, and when no file is running.
    private(set) var fileProgress: GPXImportProgress?
    /// True from a tap on Cancel until the import has stopped (it stops at the next route or track).
    private(set) var cancelRequested = false
    /// Note about files left unstarted by a cancel.
    private(set) var fileNote: String?
    /// Import runs that have ended: Health runs from any trigger (launch, background delivery, button) and
    /// file imports. The map reads the history again when this changes.
    var finishedRuns: Int { tracker.finishedRuns + finishedFiles }
    private var finishedFiles = 0
    private var tracker = HealthProgressTracker()
    private var progressAttached = false
    private var fileTask: Task<Void, Never>?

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
            Task { @MainActor in
                guard let self else { return }
                self.tracker.apply(update)
                if update.finished, !self.isRunning { self.cancelRequested = false }
            }
        }
    }

    var isRunning: Bool { if case .running = phase { true } else { false } }

    /// Marks an import as running and keeps the screen awake, because a locked phone suspends the import.
    private func begin(_ text: String) {
        phase = .running(text)
        cancelRequested = false
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func end() {
        phase = .idle
        cancelRequested = false
        fileProgress = nil
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// True while any import is in flight, including a Health run started by launch or background delivery.
    var canCancel: Bool { isRunning || healthProgress != nil }

    /// Stops the running import at the next route or track boundary. What is already imported stays,
    /// and the report says how much that was; a later import carries on from there.
    func cancel() {
        guard canCancel, !cancelRequested else { return }
        cancelRequested = true
        fileTask?.cancel()
        let coordinator = runtime.coordinator
        Task { await coordinator.cancel() }
    }

    /// Onboarding and the screen's button: asks once, then imports every Health route.
    func allowHealthAndImport() async {
        guard !isRunning else { return }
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
        guard !isRunning else { return }
        errors = []
        healthNote = nil
        begin("Importing Health routes")
        defer { end() }
        await attachProgress()
        let outcome = firstRun ? await runtime.coordinator.launch() : await runtime.coordinator.run(.manual)
        switch outcome {
        case let .imported(r):
            var line = ImportReportLine(
                title: "Health", read: r.routesImported, readUnit: "routes", kept: r.stored,
                droppedInZone: r.droppedInZone, droppedByTombstone: r.droppedByTombstone, duplicates: r.duplicates,
                skipped: r.skipped)
            if r.cancelled {
                let total = r.routesSeen - r.routesAlreadyImported
                line.cancelledNote = "Cancelled: \(r.routesImported) of \(total) routes were imported first. "
                    + "The rest is imported next time."
            }
            report.insert(line, at: 0)
            if r.cancelled {
                healthNote = nil
            } else if r.routesSeen > 0 {
                healthNote = nil
                runtime.defaults.set(true, forKey: DefaultsHealthState.workedKey)
            } else if healthWorked {
                healthNote = "No new workout routes since the last import."
            } else {
                healthNote = "No workout routes found. If you expected some, check that Trackex can read them in "
                    + "Settings > Health > Data Access & Devices > Trackex."
            }
        case .deferred:
            healthNote = "Health is locked or already importing. It will import when the phone is unlocked."
        case let .failed(message):
            errors.append("Health import failed: \(message)")
        }
    }

    func importFile(at url: URL) async {
        guard !isRunning else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        begin("Importing \(url.lastPathComponent)")
        defer { end() }
        do {
            fileProgress = nil
            let s = try await GPXImporter(sink: runtime.sink).importFile(
                at: url, fileID: url.lastPathComponent
            ) { update in Task { @MainActor [weak self] in self?.fileProgress = update } }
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
        finishedFiles += 1
    }

    /// Starts the import of the picked files as one task that `cancel()` can stop.
    func startFileSelection(_ result: Result<[URL], Error>) {
        guard !isRunning else { return }
        fileTask = Task { await fileSelection(result) }
    }

    func fileSelection(_ result: Result<[URL], Error>) async {
        errors = []
        fileNote = nil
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
}
