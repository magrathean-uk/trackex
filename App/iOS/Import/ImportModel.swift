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
    /// work. A stored Health anchor proves it too, for routes imported before the flag was kept.
    var healthWorked: Bool {
        runtime.defaults.bool(forKey: DefaultsHealthState.workedKey)
            || runtime.defaults.data(forKey: DefaultsHealthState.anchorKey) != nil
    }
    private(set) var timelineProgress: TimelineImportReport?

    private let runtime: ImportRuntime

    init(runtime: ImportRuntime) {
        self.runtime = runtime
        healthAsked = runtime.access.asked
        healthAvailable = runtime.access.available
    }

    var isRunning: Bool { if case .running = phase { true } else { false } }

    /// Marks an import as running and keeps the screen awake, because a locked phone suspends the import.
    private func begin(_ text: String) {
        phase = .running(text)
        UIApplication.shared.isIdleTimerDisabled = true
    }

    private func end() {
        phase = .idle
        timelineProgress = nil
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
        timelineProgress = nil
        defer { end() }
        do {
            if url.pathExtension.lowercased() == "gpx" {
                let s = try await GPXImporter(sink: runtime.sink).importFile(at: url, fileID: url.lastPathComponent)
                report.insert(
                    ImportReportLine(
                        title: url.lastPathComponent, read: s.parsedPoints, readUnit: "points", kept: s.receipt.stored,
                        droppedInZone: s.receipt.droppedInZone, droppedByTombstone: s.receipt.droppedByTombstone,
                        duplicates: s.receipt.duplicates, skipped: s.skippedPoints),
                    at: 0)
            } else {
                let r = try await TimelineImporter(sink: runtime.sink).importFile(at: url) { [weak self] partial in
                    Task { @MainActor in
                        guard let self, self.isRunning else { return }
                        self.timelineProgress = partial
                    }
                }
                report.insert(
                    ImportReportLine(
                        title: url.lastPathComponent, read: r.pointsRead, readUnit: "points", kept: r.stored,
                        droppedInZone: r.droppedInZone, droppedByTombstone: r.droppedByTombstone, duplicates: r.duplicates,
                        skipped: r.unknownEntries),
                    at: 0)
            }
        } catch {
            errors.append("\(url.lastPathComponent): \(error.localizedDescription)")
        }
        // Points committed before a failure stay, so ask for the upload either way: once per file.
        runtime.requestUpload()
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
