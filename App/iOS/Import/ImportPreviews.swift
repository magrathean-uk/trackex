import Foundation
import Observation
import TrackexCore
import TrackexImport

/// A picked GPX file read and previewed, waiting for Import or Cancel.
struct FilePreview: Identifiable {
    let id = UUID()
    var title: String
    var plan: GPXImportPlan
    var preview: ImportPreview { plan.preview }
}

/// The previews shown before an import is committed. Reading one writes nothing (no point, filter state,
/// Health anchor or route record), so Cancel, while reading or on the preview, leaves nothing behind.
@MainActor
@Observable
final class ImportPreviews {
    enum HealthResult: Equatable {
        case ready, empty, cancelled, locked
        case failed(String)
    }

    /// True while Health is read for the preview of a manual import.
    private(set) var healthChecking = false
    /// What the manual Health import would add, waiting for Import or Cancel.
    private(set) var health: ImportPreview?
    /// The text of the GPX row while picked files are read; nil when none are.
    private(set) var fileChecking: String?
    /// Picked files read and previewed, waiting for Import or Cancel.
    private(set) var files: [FilePreview] = []

    var healthBusy: Bool { healthChecking || health != nil }
    var filesBusy: Bool { fileChecking != nil || !files.isEmpty }

    private var healthTask: Task<ImportPreview, any Error>?
    private var fileTask: Task<Void, Never>?

    func readHealth(_ importer: HealthRouteImporter, previewer: any ImportPreviewing) async -> HealthResult {
        healthChecking = true
        defer {
            healthChecking = false
            healthTask = nil
        }
        let task = Task { try await importer.preview(with: previewer) }
        healthTask = task
        do {
            let preview = try await task.value
            guard preview.routes > 0 else { return .empty }
            health = preview
            return .ready
        } catch is CancellationError {
            return .cancelled
        } catch let error as HealthImportError where error == .storeInaccessible {
            return .locked
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Stops reading Health and drops the preview; true when a shown preview was dropped.
    func cancelHealth() -> Bool {
        healthTask?.cancel()
        defer { health = nil }
        return health != nil
    }

    /// The confirmed Health preview, removed from the screen.
    func takeHealth() -> ImportPreview? {
        defer { health = nil }
        return health
    }

    /// Reads and previews the files one at a time; `failed` gets one message per file that cannot be read,
    /// `finished` is told whether the reading was cancelled (every preview is then dropped).
    func startFiles(
        _ urls: [URL], sink: any PointSink, previewer: any ImportPreviewing,
        failed: @escaping (String) -> Void, finished: @escaping (_ cancelled: Bool) -> Void
    ) {
        fileChecking = "Checking files"
        fileTask = Task {
            for url in urls {
                if Task.isCancelled { break }
                let scoped = url.startAccessingSecurityScopedResource()
                fileChecking = "Checking \(url.lastPathComponent)"
                do {
                    let plan = try await GPXImporter(sink: sink).prepare(
                        at: url, fileID: url.lastPathComponent, previewer: previewer)
                    files.append(FilePreview(title: url.lastPathComponent, plan: plan))
                } catch is CancellationError {
                } catch {
                    failed("\(url.lastPathComponent): \(error.localizedDescription)")
                }
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            let cancelled = Task.isCancelled
            if cancelled { files = [] }
            fileChecking = nil
            fileTask = nil
            finished(cancelled)
        }
    }

    /// Stops reading files and drops their previews; true when shown previews were dropped.
    func cancelFiles() -> Bool {
        fileTask?.cancel()
        defer { files = [] }
        return !files.isEmpty
    }

    /// The confirmed file plans, removed from the screen; empty while files are still being read.
    func takeFiles() -> [GPXImportPlan] {
        guard fileChecking == nil else { return [] }
        defer { files = [] }
        return files.map(\.plan)
    }
}
