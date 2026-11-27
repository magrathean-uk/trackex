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

/// The privacy rules a GPX file is cut by: the zone circles and the deleted areas, read when the export runs.
public struct GPXExportRules: Sendable, Hashable {
    public var clipCircles: [ZoneCircle]
    public var purgedAreas: [PurgedArea]
    /// The store's rules revision the two lists were read at, in the same transaction; nil without a store. Two
    /// reads with equal revisions saw no zone or deletion written in between, whatever the lists returned.
    public var revision: Int64?

    public init(clipCircles: [ZoneCircle], purgedAreas: [PurgedArea] = [], revision: Int64? = nil) {
        self.clipCircles = clipCircles
        self.purgedAreas = purgedAreas
        self.revision = revision
    }
}

/// One day screen's GPX export: built when Export is tapped, handed to a share sheet through `file`.
///
/// A file finished after `cancel()` (the screen went away or changed day) or after `allowed` turned
/// false (a deletion started) is deleted on arrival and never shown. The rules are read when the export
/// starts and again once the file is made: a zone or deletion written meanwhile deletes that file and the
/// export runs again under the new rules (#211).
@MainActor @Observable
public final class GPXExportJob {
    public typealias Maker = @Sendable (LocalDay, [Point], [ZoneCircle], [PurgedArea]) async -> GPXTempFile?
    public typealias Rules = @Sendable () async throws -> GPXExportRules

    /// Runs under rules that keep changing give up after this many files, rather than loop.
    static let maxAttempts = 3

    public private(set) var busy = false
    public var file: GPXTempFile?
    public var failed = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let maker: Maker

    public init(maker: @escaping Maker = { await GPXTempFile.make(day: $0, points: $1, clipCircles: $2, purgedAreas: $3) }) {
        self.maker = maker
    }

    /// An export under fixed rules.
    public func start(
        day: LocalDay, points: [Point], clipCircles: [ZoneCircle], purgedAreas: [PurgedArea] = [],
        allowed: @escaping @MainActor () -> Bool
    ) {
        let rules = GPXExportRules(clipCircles: clipCircles, purgedAreas: purgedAreas)
        start(day: day, points: points, rules: { rules }, allowed: allowed)
    }

    /// An export under the rules `rules` reads, checked again after the file is made.
    public func start(
        day: LocalDay, points: [Point], rules: @escaping Rules, allowed: @escaping @MainActor () -> Bool
    ) {
        guard allowed(), !busy else { return }
        busy = true
        generation += 1
        let mine = generation
        let maker = maker
        task = Task {
            var made: GPXTempFile?
            for _ in 0..<Self.maxAttempts {
                guard let before = try? await rules(), generation == mine else { break }
                made = await maker(day, points, before.clipCircles, before.purgedAreas)
                // Rules that cannot be read again count as changed: the file is never shown unchecked.
                guard made != nil else { break }
                if let after = try? await rules(), after == before { break }
                made?.remove()
                made = nil
            }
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
