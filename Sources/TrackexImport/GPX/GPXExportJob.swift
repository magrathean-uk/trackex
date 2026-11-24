import Foundation
import Observation
import TrackexCore

/// A GPX file written to its own temporary directory, removed by `remove()`.
public struct GPXTempFile: Identifiable, Sendable {
    public let id = UUID()
    public let url: URL

    public init(url: URL) { self.url = url }

    /// The day's GPX written to a temporary file, built off the calling actor; nil when there is nothing
    /// to export or the write fails.
    public static func make(
        day: LocalDay, points: [Point], clipCircles: [ZoneCircle], purgedAreas: [PurgedArea] = []
    ) async -> GPXTempFile? {
        await Task.detached(priority: .userInitiated) {
            guard let data = GPXExporter.data(for: day, points: points, clipCircles: clipCircles, purgedAreas: purgedAreas)
            else { return nil }
            let base = FileManager.default.temporaryDirectory
            guard let url = try? GPXExporter.writeFile(data, named: GPXExporter.fileName(for: day), in: base) else {
                return nil
            }
            return GPXTempFile(url: url)
        }.value
    }

    public func remove() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

/// One day screen's GPX export: built when Export is tapped, handed to a share sheet through `file`.
///
/// A file finished after `cancel()` (the screen went away or changed day) or after `allowed` turned
/// false (a deletion started) is deleted on arrival and never shown.
@MainActor @Observable
public final class GPXExportJob {
    public typealias Maker = @Sendable (LocalDay, [Point], [ZoneCircle], [PurgedArea]) async -> GPXTempFile?

    public private(set) var busy = false
    public var file: GPXTempFile?
    public var failed = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let maker: Maker

    public init(maker: @escaping Maker = { await GPXTempFile.make(day: $0, points: $1, clipCircles: $2, purgedAreas: $3) }) {
        self.maker = maker
    }

    public func start(
        day: LocalDay, points: [Point], clipCircles: [ZoneCircle], purgedAreas: [PurgedArea] = [],
        allowed: @escaping @MainActor () -> Bool
    ) {
        guard allowed(), !busy else { return }
        busy = true
        generation += 1
        let mine = generation
        let maker = maker
        task = Task {
            let made = await maker(day, points, clipCircles, purgedAreas)
            guard generation == mine else {
                made?.remove()
                return
            }
            busy = false
            guard let made else {
                failed = true
                return
            }
            if allowed() { file = made } else { made.remove() }
        }
    }

    /// Closes the share sheet and deletes its file.
    public func close() {
        file?.remove()
        file = nil
    }

    /// Abandons a pending export and closes any share sheet: whatever the pending one finishes with is
    /// deleted on arrival.
    public func cancel() {
        generation += 1
        busy = false
        failed = false
        task?.cancel()
        close()
    }

    /// Returns once the latest export task has finished.
    public func finished() async { await task?.value }
}
