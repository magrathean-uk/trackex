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
    /// Import runs that have ended: Health runs from any trigger (launch, background delivery, button) and
    /// file imports. The map reads the history again when this changes.
    var finishedRuns: Int { tracker.finishedRuns + finishedFiles }
    private var finishedFiles = 0
    private var tracker = HealthProgressTracker()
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
            Task { @MainActor in self?.tracker.apply(update) }
        }
    }

    var isRunning: Bool { if case .running = phase { true } else { false } }

    /// Marks an import as running and keeps the screen awake, because a locked phone suspends the import.
    private func begin(_ text: String) {
        phase = .running(text)
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func end() {
        phase = .idle
        UIApplication.shared.isIdleTimerDisabled = false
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
            report.insert(
                ImportReportLine(
                    title: "Health", read: r.routesImported, readUnit: "routes", kept: r.stored,
                    droppedInZone: r.droppedInZone, droppedByTombstone: r.droppedByTombstone, duplicates: r.duplicates,
                    skipped: r.skipped),
                at: 0)
            if r.routesSeen > 0 {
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
            let s = try await GPXImporter(sink: runtime.sink).importFile(at: url, fileID: url.lastPathComponent)
            report.insert(
                ImportReportLine(
                    title: url.lastPathComponent, read: s.parsedPoints, readUnit: "points", kept: s.receipt.stored,
                    droppedInZone: s.receipt.droppedInZone, droppedByTombstone: s.receipt.droppedByTombstone,
                    duplicates: s.receipt.duplicates, skipped: s.skippedPoints),
                at: 0)
        } catch {
            errors.append("\(url.lastPathComponent): \(error.localizedDescription)")
        }
        // Points committed before a failure stay, so ask for the upload either way: once per file.
        runtime.requestUpload()
        finishedFiles += 1
    }

    func fileSelection(_ result: Result<[URL], Error>) async {
        errors = []
        switch result {
        case let .success(urls):
            for url in urls { await importFile(at: url) }
        case let .failure(failure):
            errors.append("The file could not be opened: \(failure.localizedDescription)")
        }
    }
}
