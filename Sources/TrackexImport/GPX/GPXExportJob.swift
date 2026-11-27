import Foundation
import Observation
import TrackexCore

/// A GPX file written to its own temporary directory, removed by `remove()`.
public struct GPXTempFile: Identifiable, Sendable {
    public let id = UUID()
    public let url: URL

    public init(url: URL) { self.url = url }

    /// The day's GPX bytes, built off the calling actor; nil when there is nothing to export.
    public static func bytes(
        day: LocalDay, points: [Point], clipCircles: [ZoneCircle], purgedAreas: [PurgedArea] = []
    ) async -> Data? {
        await Task.detached(priority: .userInitiated) {
            GPXExporter.data(for: day, points: points, clipCircles: clipCircles, purgedAreas: purgedAreas)
        }.value
    }

    /// `data` written to its own temporary directory; nil when the write fails.
    public static func write(_ data: Data, day: LocalDay) -> GPXTempFile? {
        let base = FileManager.default.temporaryDirectory
        return (try? GPXExporter.writeFile(data, named: GPXExporter.fileName(for: day), in: base)).map(GPXTempFile.init)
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
/// The bytes are built in memory under the rules read when the export runs. Publication (writing the file and
/// handing it to the share sheet) happens on the main actor with no await before it, and only when the store's
/// rules revision read right then (`revisionNow`) is the one the bytes were cut by; otherwise the export runs again
/// under the new rules (round 3 blocker 5). A zone or deletion written after publication reaches the screen as a
/// revision notification, and `rulesChanged(to:)` closes the share and deletes the file. A file finished after
/// `cancel()` (the screen went away or changed day) or after `allowed` turned false (a deletion started) is never
/// written.
@MainActor @Observable
public final class GPXExportJob {
    public typealias Maker = @Sendable (LocalDay, [Point], [ZoneCircle], [PurgedArea]) async -> Data?
    public typealias Writer = @MainActor (Data, LocalDay) -> GPXTempFile?
    public typealias Rules = @Sendable () async throws -> GPXExportRules
    public typealias RevisionNow = @MainActor () -> Int64?

    /// Runs under rules that keep changing give up after this many, rather than loop.
    static let maxAttempts = 3

    public private(set) var busy = false
    public var file: GPXTempFile?
    public var failed = false
    /// The rules revision the open file was cut by.
    @ObservationIgnored private var fileRevision: Int64?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let maker: Maker
    @ObservationIgnored private let writer: Writer

    public init(
        maker: @escaping Maker = { await GPXTempFile.bytes(day: $0, points: $1, clipCircles: $2, purgedAreas: $3) },
        writer: @escaping Writer = { GPXTempFile.write($0, day: $1) }
    ) {
        self.maker = maker
        self.writer = writer
    }

    /// An export under fixed rules.
    public func start(
        day: LocalDay, points: [Point], clipCircles: [ZoneCircle], purgedAreas: [PurgedArea] = [],
        allowed: @escaping @MainActor () -> Bool
    ) {
        let rules = GPXExportRules(clipCircles: clipCircles, purgedAreas: purgedAreas)
        start(day: day, points: points, rules: { rules }, revisionNow: { nil }, allowed: allowed)
    }

    /// An export under the rules `rules` reads, published only while `revisionNow` still gives their revision.
    public func start(
        day: LocalDay, points: [Point], rules: @escaping Rules, revisionNow: @escaping RevisionNow,
        allowed: @escaping @MainActor () -> Bool
    ) {
        guard allowed(), !busy else { return }
        busy = true
        generation += 1
        let mine = generation
        let maker = maker
        task = Task {
            var published: (file: GPXTempFile, revision: Int64?)?
            for _ in 0..<Self.maxAttempts {
                guard let read = try? await rules(), generation == mine,
                      let bytes = await maker(day, points, read.clipCircles, read.purgedAreas)
                else { break }
                guard generation == mine else { return }
                // From here to the end of the task nothing awaits: a rule written after this check reaches the
                // screen as a notification and closes the share.
                guard revisionNow() == read.revision else { continue }
                guard allowed() else { break }
                published = writer(bytes, day).map { ($0, read.revision) }
                break
            }
            guard generation == mine else {
                published?.file.remove()
                return
            }
            busy = false
            guard let published else {
                failed = allowed()
                return
            }
            file = published.file
            fileRevision = published.revision
        }
    }

    /// A rules revision the screen was told of: an open share made under another one is closed. A pending export
    /// is left to run: it publishes only under the revision current at that moment, and runs again otherwise.
    public func rulesChanged(to revision: Int64?) {
        if file != nil, fileRevision != revision { close() }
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
