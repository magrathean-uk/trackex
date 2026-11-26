import Foundation
import TrackexCore
import TrackexStore

/// The dry run an import preview needs from the store: what one commit would do now, writing nothing.
/// `GRDBPointSink` is the implementation; tests may use a scripted conformer.
public protocol ImportPreviewing: Sendable {
    func preview(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool, excluding seen: Set<StoredPointKey>
    ) async throws -> CommitPreview

    /// The zones and deletions in force now; a preview captures it, its commit checks it.
    func rulesRevision() async throws -> StoreRulesRevision
}

extension GRDBPointSink: ImportPreviewing {}

/// A sink whose commit can be bound to an import preview's rules (`GRDBPointSink.commit(_:origin:endOfStream:rules:)`):
/// the revision is checked inside the write transaction and a change throws `StoreError.rulesChanged`.
public protocol RulesCheckedSink: PointSink {
    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool, rules: StoreRulesRevision) async throws
        -> PointSinkReceipt
}

extension GRDBPointSink: RulesCheckedSink {}

/// Import runs and their undo (IMP-12, DEC-058), for the Import screen. `GRDBPointSink` is the
/// implementation: each GPX file and each Health run commits through a sink of its own, so its points can
/// be listed and undone as one import, and nothing else (tracking or another import) is touched.
public protocol ImportRecording: Sendable {
    /// The sink for one new import of `source`; its points are recorded under one import run.
    func importSink(_ source: PointSource, title: String) -> any PointSink
    /// The newest import runs that stored points, newest first.
    func importRuns(limit: Int) async throws -> [ImportRun]
    /// Removes the run's points at once and queues the hub delete of their keys; the points removed.
    @discardableResult
    func undoImport(_ id: Int64) async throws -> Int
}

extension GRDBPointSink: ImportRecording {
    public func importSink(_ source: PointSource, title: String) -> any PointSink {
        importing(source, title: title)
    }
}

/// What an import would do if it were committed now: shown before "Import", nothing written.
public struct ImportPreview: Sendable, Hashable {
    /// GPX tracks, or Health workout routes not imported before.
    public var routes: Int
    /// Usable points read (the ones the import would commit).
    public var points: Int
    /// Points left out as unusable (impossible position or time, or too inaccurate).
    public var skipped: Int
    /// Local days of the earliest and latest usable point; nil when there are none.
    public var firstDay: LocalDay?
    public var lastDay: LocalDay?
    /// `stored` is what would be added; the rest is what zones, deletions and duplicates would drop.
    public var receipt: PointSinkReceipt

    public init(
        routes: Int = 0, points: Int = 0, skipped: Int = 0, firstDay: LocalDay? = nil, lastDay: LocalDay? = nil,
        receipt: PointSinkReceipt = PointSinkReceipt()
    ) {
        self.routes = routes
        self.points = points
        self.skipped = skipped
        self.firstDay = firstDay
        self.lastDay = lastDay
        self.receipt = receipt
    }
}

/// Builds an `ImportPreview` route by route, carrying the keys earlier routes would store so a point
/// repeated across routes counts as a duplicate, as it would in the real commits. `seen` starts with the
/// keys of earlier files of the same preview, so several files share one duplicate set.
struct ImportPreviewTally {
    private(set) var preview = ImportPreview()
    private(set) var seen: Set<StoredPointKey>

    init(seen: Set<StoredPointKey> = []) {
        self.seen = seen
    }

    mutating func add(
        _ points: [Point], origin: PointOrigin, skipped: Int, previewer: any ImportPreviewing
    ) async throws {
        preview.routes += 1
        preview.points += points.count
        preview.skipped += skipped
        for p in points {
            if preview.firstDay.map({ p.day < $0 }) ?? true { preview.firstDay = p.day }
            if preview.lastDay.map({ p.day > $0 }) ?? true { preview.lastDay = p.day }
        }
        guard !points.isEmpty else { return }
        let r = try await previewer.preview(points, origin: origin, endOfStream: true, excluding: seen)
        preview.receipt.stored += r.receipt.stored
        preview.receipt.droppedInZone += r.receipt.droppedInZone
        preview.receipt.droppedByTombstone += r.receipt.droppedByTombstone
        preview.receipt.duplicates += r.receipt.duplicates
        seen.formUnion(r.keys)
    }
}
