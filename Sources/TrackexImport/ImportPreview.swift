import Foundation
import TrackexCore
import TrackexStore

/// The dry run an import preview needs from the store: what one commit would do now, writing nothing.
/// `GRDBPointSink` is the implementation; tests may use a scripted conformer.
public protocol ImportPreviewing: Sendable {
    func preview(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool, excluding seen: Set<StoredPointKey>
    ) async throws -> CommitPreview
}

extension GRDBPointSink: ImportPreviewing {}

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
/// repeated across routes counts as a duplicate, as it would in the real commits.
struct ImportPreviewTally {
    private(set) var preview = ImportPreview()
    private var seen: Set<StoredPointKey> = []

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
