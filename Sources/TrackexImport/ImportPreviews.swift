import Foundation
import Observation
import TrackexCore
import TrackexStore

/// A picked GPX file read and previewed, waiting for Import or Cancel.
public struct FilePreview: Identifiable, Sendable {
    public let id = UUID()
    public var title: String
    public var plan: GPXImportPlan
    public var preview: ImportPreview { plan.preview }
}

/// The previews shown before an import is committed. Reading one writes nothing (no point, filter state,
/// Health anchor or route record), so Cancel, while reading or on the preview, leaves nothing behind. It
/// lives here rather than in the app so its rules are tested on the host.
@MainActor
@Observable
public final class ImportPreviews {
    public enum HealthResult: Equatable, Sendable {
        case ready, empty, cancelled, locked
        case failed(String)
    }

    /// True while Health is read for the preview of a manual import.
    public private(set) var healthChecking = false
    /// How far the Health read has got (routes read of routes to read); nil until the routes are known.
    public private(set) var healthProgress: HealthImportProgress?
    /// What the manual Health import would add, waiting for Import or Cancel; its routes are the ones the
    /// Import commits.
    public private(set) var health: HealthImportPlan?
    /// The text of the GPX row while picked files are read; nil when none are.
    public private(set) var fileChecking: String?
    /// Picked files read and previewed, waiting for Import or Cancel.
    public private(set) var files: [FilePreview] = []

    public var healthBusy: Bool { healthChecking || health != nil }
    public var filesBusy: Bool { fileChecking != nil || !files.isEmpty }

    private var healthTask: Task<HealthImportPlan, any Error>?
    private var fileTask: Task<Void, Never>?

    /// The most file bytes previewed together: every preview holds its parsed points until Import or Cancel.
    public static let maximumCombinedBytes = 50_000_000

    public init() {}

    /// Reads what a Health import would add now. A preview with no routes is shown only with `offerEmpty`
    /// (Health not confirmed yet: its Import turns on background import); otherwise it is `.empty`. A
    /// Cancel always wins, also over a result that has arrived but not been shown yet.
    public func readHealth(
        _ importer: HealthRouteImporter, previewer: any ImportPreviewing, offerEmpty: Bool = false
    ) async -> HealthResult {
        healthChecking = true
        healthProgress = nil
        defer {
            healthChecking = false
            healthProgress = nil
            healthTask = nil
        }
        let progress: @Sendable (HealthImportProgress) -> Void = { [weak self] step in
            Task { @MainActor [weak self] in
                guard let self, self.healthChecking else { return }
                self.healthProgress = step
            }
        }
        let task = Task { try await importer.preview(with: previewer, progress: progress) }
        healthTask = task
        do {
            let plan = try await task.value
            if task.isCancelled { return .cancelled }
            guard !plan.routeIDs.isEmpty || offerEmpty else { return .empty }
            health = plan
            return .ready
        } catch is CancellationError {
            return .cancelled
        } catch let error as HealthImportError where error == .storeInaccessible {
            return .locked
        } catch {
            return task.isCancelled ? .cancelled : .failed(error.localizedDescription)
        }
    }

    /// Stops reading Health and drops the preview; true when a shown preview was dropped.
    public func cancelHealth() -> Bool {
        healthTask?.cancel()
        defer { health = nil }
        return health != nil
    }

    /// The confirmed Health preview, removed from the screen. While another import runs (`blocked`) it
    /// stays on the screen and nothing is returned, so the owner can confirm it again later.
    public func takeHealth(blocked: Bool) -> HealthImportPlan? {
        guard !blocked else { return nil }
        defer { health = nil }
        return health
    }

    /// Reads and previews the files one at a time, sharing one duplicate set (a point in two files counts
    /// once, as the commits in order would); `failed` gets one message per file that cannot be read,
    /// `finished` is told whether the reading was cancelled (every preview is then dropped).
    public func startFiles(
        _ urls: [URL], sink: any PointSink, previewer: any ImportPreviewing,
        failed: @escaping (String) -> Void, finished: @escaping (_ cancelled: Bool) -> Void
    ) {
        fileChecking = "Checking files"
        fileTask = Task {
            var seen: Set<StoredPointKey> = []
            var previewedBytes = 0
            for url in urls {
                if Task.isCancelled { break }
                let scoped = url.startAccessingSecurityScopedResource()
                fileChecking = "Checking \(url.lastPathComponent)"
                do {
                    // Every preview keeps its parsed points until Import or Cancel, so the files read together
                    // are capped in size. An unreadable size counts as zero: the read itself then reports it.
                    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    guard previewedBytes + size <= Self.maximumCombinedBytes else {
                        throw GPXImportError.combinedTooLarge(limitMegabytes: Self.maximumCombinedBytes / 1_000_000)
                    }
                    let plan = try await GPXImporter(sink: sink).prepare(
                        at: url, fileID: url.lastPathComponent, previewer: previewer, seen: &seen)
                    // Charged only once a preview is kept: a file the importer refuses retains nothing.
                    previewedBytes += size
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

    /// Previews `plans` again under the zones and deletions in force now and shows them for a second
    /// confirmation: what an import does when they changed since the first preview. Nothing is read from
    /// the files and nothing is written; `cancelFiles()` stops it like a first reading.
    public func refreshFiles(
        _ plans: [GPXImportPlan], sink: any PointSink, previewer: any ImportPreviewing,
        failed: @escaping (String) -> Void, finished: @escaping (_ cancelled: Bool) -> Void
    ) {
        fileChecking = "Checking files again"
        fileTask = Task {
            do {
                let fresh = try await GPXImporter(sink: sink).refreshed(plans, previewer: previewer)
                files = fresh.map { FilePreview(title: $0.fileID, plan: $0) }
            } catch is CancellationError {
            } catch {
                failed(error.localizedDescription)
            }
            let cancelled = Task.isCancelled
            if cancelled { files = [] }
            fileChecking = nil
            fileTask = nil
            finished(cancelled)
        }
    }

    /// Stops reading files and drops their previews; true when shown previews were dropped.
    public func cancelFiles() -> Bool {
        if let fileTask {
            fileTask.cancel()
            // The file in hand is read and parsed to its end first, which can take a while: say Cancel was heard.
            fileChecking = "Stopping"
        }
        defer { files = [] }
        return !files.isEmpty
    }

    /// The confirmed file plans, removed from the screen; empty while files are still being read.
    public func takeFiles() -> [GPXImportPlan] {
        guard fileChecking == nil else { return [] }
        defer { files = [] }
        return files.map(\.plan)
    }
}
