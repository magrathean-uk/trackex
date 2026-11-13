import Foundation
import Observation
import TrackexCore
import TrackexImport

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
    private(set) var error: String?
    private(set) var healthAsked: Bool
    private(set) var healthAvailable: Bool
    private(set) var healthNote: String?
    private(set) var timelineProgress: TimelineImportReport?

    private let runtime: ImportRuntime

    init(runtime: ImportRuntime) {
        self.runtime = runtime
        healthAsked = runtime.access.asked
        healthAvailable = runtime.access.available
    }

    var isRunning: Bool { if case .running = phase { true } else { false } }

    /// Onboarding and the screen's button: asks once, then imports every Health route.
    func allowHealthAndImport() async {
        guard !isRunning else { return }
        error = nil
        healthNote = nil
        let askedBefore = runtime.access.asked
        do {
            try await runtime.access.requestOnce()
        } catch {
            self.error = "Health access could not be requested: \(error.localizedDescription)"
            return
        }
        healthAsked = runtime.access.asked
        // The first grant in this process also registers background delivery, which launch skipped.
        await importHealth(firstRun: healthAsked && !askedBefore)
    }

    func importHealth(firstRun: Bool = false) async {
        guard !isRunning else { return }
        phase = .running("Importing Health routes")
        defer { phase = .idle }
        let outcome = firstRun ? await runtime.coordinator.launch() : await runtime.coordinator.run(.manual)
        switch outcome {
        case let .imported(r):
            report.insert(
                ImportReportLine(
                    title: "Health", read: r.routesImported, readUnit: "routes", kept: r.stored,
                    droppedInZone: r.droppedInZone, droppedByTombstone: r.droppedByTombstone, duplicates: r.duplicates),
                at: 0)
            healthNote = r.routesSeen == 0 ? "No workout routes found in Health." : nil
        case .deferred:
            healthNote = "Health is locked or already importing. It will import when the phone is unlocked."
        case let .failed(message):
            error = "Health import failed: \(message)"
        }
    }

    func importFile(at url: URL) async {
        guard !isRunning else { return }
        error = nil
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        phase = .running("Importing \(url.lastPathComponent)")
        timelineProgress = nil
        defer {
            phase = .idle
            timelineProgress = nil
        }
        do {
            if url.pathExtension.lowercased() == "gpx" {
                let data = try Data(contentsOf: url)
                let s = try await GPXImporter(sink: runtime.sink).importFile(data, fileID: url.lastPathComponent)
                report.insert(
                    ImportReportLine(
                        title: url.lastPathComponent, read: s.parsedPoints, readUnit: "points", kept: s.receipt.stored,
                        droppedInZone: s.receipt.droppedInZone, droppedByTombstone: s.receipt.droppedByTombstone,
                        duplicates: s.receipt.duplicates),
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
                        droppedInZone: r.droppedInZone, droppedByTombstone: r.droppedByTombstone, duplicates: r.duplicates),
                    at: 0)
            }
        } catch {
            self.error = "\(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    func fileSelection(_ result: Result<[URL], Error>) async {
        switch result {
        case let .success(urls):
            for url in urls { await importFile(at: url) }
        case let .failure(failure):
            error = "The file could not be opened: \(failure.localizedDescription)"
        }
    }
}
