import Foundation
import Observation
import TrackexCore

/// A GPX file removed by `remove()`. One made by `write(_:day:)` sits in a temporary directory of its own, which
/// goes with it; one made from any other URL is removed alone, never its folder.
public struct GPXTempFile: Identifiable, Sendable {
    public let id = UUID()
    public let url: URL
    private let ownsFolder: Bool

    public init(url: URL) {
        self.url = url
        ownsFolder = false
    }

    private init(ownedFolderFile url: URL) {
        self.url = url
        ownsFolder = true
    }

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
        return (try? GPXExporter.writeFile(data, named: GPXExporter.fileName(for: day), in: base)).map { GPXTempFile(ownedFolderFile: $0) }
    }

    /// Deletes the folders an ended process left in `base`; run at launch, before any export.
    public static func removeLeftovers(in base: URL = FileManager.default.temporaryDirectory) {
        let manager = FileManager.default
        let names = (try? manager.contentsOfDirectory(atPath: base.path)) ?? []
        for name in names where name.hasPrefix(GPXExporter.folderPrefix) {
            try? manager.removeItem(at: base.appendingPathComponent(name))
        }
    }

    public func remove() {
        try? FileManager.default.removeItem(at: ownsFolder ? url.deletingLastPathComponent() : url)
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
/// written. `allowed` is also false while the day reloads after a rule change, which a retry outlasts; `blocked` says
/// that no reload will allow the export again, and then nothing more is read or made.
@MainActor @Observable
public final class GPXExportJob {
    public typealias Maker = @Sendable (LocalDay, [Point], [ZoneCircle], [PurgedArea]) async -> Data?
    public typealias Writer = @MainActor (Data, LocalDay) -> GPXTempFile?
    public typealias Rules = @Sendable () async throws -> GPXExportRules
    public typealias RevisionNow = @MainActor () -> Int64?

    /// Runs under rules that keep changing give up after this many, rather than loop.
    static let maxAttempts = 3

    /// Why an export produced no file (#303): the day has nothing the rules let through, or something went wrong.
    public enum Failure: Sendable, Equatable { case noEligibleGeometry, couldNotMake }

    public private(set) var busy = false
    public var file: GPXTempFile?
    public var failure: Failure?
    /// Either failure; the alert's binding. Setting it false dismisses the message.
    public var failed: Bool {
        get { failure != nil }
        set { if !newValue { failure = nil } }
    }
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
    /// Once `blocked` is true around a read, no further read or maker starts.
    public func start(
        day: LocalDay, points: [Point], rules: @escaping Rules, revisionNow: @escaping RevisionNow,
        allowed: @escaping @MainActor () -> Bool, blocked: @escaping @MainActor () -> Bool = { false }
    ) {
        guard allowed(), !busy else { return }
        busy = true
        failure = nil
        generation += 1
        let mine = generation
        let maker = maker
        task = Task {
            var published: (file: GPXTempFile, revision: Int64?)?
            var why = Failure.couldNotMake
            for _ in 0..<Self.maxAttempts {
                // Both sides of the read: a deletion may have started during the last maker, or during this read.
                guard !blocked(), let read = try? await rules(), generation == mine, !blocked() else { break }
                let made = await maker(day, points, read.clipCircles, read.purgedAreas)
                guard generation == mine else { return }
                // From here to the end of the task nothing awaits: a rule written after this check reaches the
                // screen as a notification and closes the share. It comes before the result is read, since "nothing
                // to write" under old rules says nothing about the new ones.
                guard revisionNow() == read.revision else { continue }
                // The maker gives nil only when the rules leave nothing to write.
                guard let bytes = made else {
                    why = .noEligibleGeometry
                    break
                }
                // Checked only under settled rules: a day that reloads after a zone change allows no export meanwhile.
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
                failure = allowed() ? why : nil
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
        failure = nil
        task?.cancel()
        close()
    }

    /// Returns once the latest export task has finished.
    public func finished() async { await task?.value }
}
