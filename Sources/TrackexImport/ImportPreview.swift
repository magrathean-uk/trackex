import Foundation
import TrackexCore
import TrackexStore

/// What an import has to know of the points already stored. `GRDBPointSink` is the implementation; a conformer that
/// holds nothing keeps the defaults.
public protocol HeldRecordingReading: Sendable {
    /// The stored points of `source` in that time, oldest first.
    func heldPoints(of source: PointSource, from first: Date, through last: Date) async throws -> [HeldRecordingPoint]
    /// The UTC offset in minutes the phone or the Watch recorded near `date`; nil when neither recorded then.
    func recordedOffsetMinutes(near date: Date) async throws -> Int?
}

extension HeldRecordingReading {
    public func heldPoints(of source: PointSource, from first: Date, through last: Date) async throws -> [HeldRecordingPoint] {
        []
    }

    public func recordedOffsetMinutes(near date: Date) async throws -> Int? { nil }
}

extension GRDBPointSink: HeldRecordingReading {}

/// A sink that can be asked what it holds, so an import leaves out the part of a recording that overlaps another.
public protocol RecordingSink: PointSink, HeldRecordingReading {
    /// Gives the stored points of `source` at these times a break before them.
    func startLines(of source: PointSource, at milliseconds: [Int64]) async throws
}

extension GRDBPointSink: RecordingSink {}

/// A recording sink that writes an import's points and line starts in one transaction.
public protocol LineCommittingSink: RecordingSink {
    /// Commits `points` and gives the stored points of their source at `startingLines` a break before them. With
    /// `rules`, a changed revision throws `StoreError.rulesChanged`. Any failure leaves both unwritten.
    func commit(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool, startingLines: [Int64], rules: StoreRulesRevision?
    ) async throws -> PointSinkReceipt
}

extension GRDBPointSink: LineCommittingSink {}

/// The dry run an import preview needs from the store: what one commit would do now, writing nothing.
/// `GRDBPointSink` is the implementation; tests may use a scripted conformer.
public protocol ImportPreviewing: HeldRecordingReading {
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

/// The sink of one import run that keeps how much the import holds and whether it went in whole, so a run cut off
/// part way (cancelled, failed, or the app was ended) can be told from a complete one after a relaunch.
public protocol ImportRunSink: PointSink {
    /// This sink for an import of `points` points.
    func expectingPoints(_ points: Int) -> any PointSink
    /// The whole import is in; `tracks` are the points it read, for a file.
    func finishImportRun(reading tracks: [[Point]]) async throws
}

extension GRDBPointSink: ImportRunSink {
    public func expectingPoints(_ points: Int) -> any PointSink { expecting(points) }
}

/// Records that everything `sink`'s import had to add is in. In a task of its own, so a cancel that comes after the
/// last commit does not leave a complete import listed as cut off; a failed write does, and importing again mends it.
func finishImportRun(of sink: any PointSink, reading tracks: [[Point]] = []) async {
    guard let run = sink as? any ImportRunSink else { return }
    _ = await Task { try? await run.finishImportRun(reading: tracks) }.value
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
    /// Points left out because another recording of the same trip is held already (`RecordingCut`).
    public var overlapping = 0
    /// Health routes that could not be read now; a later import tries them again.
    public var unreadable = 0
    /// Health routes with no time zone of their own and nothing recorded near them: they take this iPhone's.
    public var assumedZone = 0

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

    /// Says when routes are filed under a time zone nobody recorded; nil when every one has its own.
    public var zoneNote: String? {
        guard assumedZone > 0 else { return nil }
        let which = assumedZone == 1 ? "1 route has no time zone of its own and is"
            : "\(assumedZone.formatted()) routes have no time zone of their own and are"
        return "\(which) filed under the time zone this iPhone is in now, so one made elsewhere can land on another hour or day."
    }
}

/// What the earlier routes of a preview would store: a point repeated across routes counts as a duplicate, and one
/// that overlaps an earlier route as an overlap, as they would in the real commits. Several files previewed
/// together share one.
public struct PreviewedPoints: Sendable {
    private(set) var keys: Set<StoredPointKey> = []
    /// The points themselves, one list per route, each oldest first.
    private var routes: [[HeldRecordingPoint]] = []
    /// The greatest time in `routes`; nil while there is none.
    private var latestEnd: Int64?
    /// Times of the points, stored or previewed, that the earlier commits would have given a break.
    private var lineStarts: Set<Int64> = []

    public init() {}

    mutating func add(_ cut: RecordingCut, stored: [StoredPointKey]) {
        keys.formUnion(stored)
        lineStarts.formUnion(cut.lineStarts)
        let new = Set(stored)
        var route: [HeldRecordingPoint] = []
        // A point the commit would leave out breaks the line, as it does in the store; one held already does not.
        var gap = false
        for point in cut.points.sorted(by: { $0.timestamp < $1.timestamp }) {
            var held = HeldRecordingPoint(point)
            guard new.contains(StoredPointKey(point)) else {
                gap = gap || !cut.repeated.contains(held.milliseconds)
                continue
            }
            guard held.milliseconds != route.last?.milliseconds else { continue }
            held.breakBefore = held.breakBefore || gap
            gap = false
            route.append(held)
        }
        guard let end = route.last?.milliseconds else { return }
        routes.append(route)
        latestEnd = max(latestEnd ?? end, end)
    }

    /// Whether an earlier route can have a point at `first` or later; false spares looking through them.
    func reaches(_ first: Int64) -> Bool {
        latestEnd.map { first <= $0 } ?? false
    }

    /// The points from `first` to `last`, together with `stored`, oldest first, with the breaks the earlier routes'
    /// commits would have left.
    func points(from first: Int64, through last: Int64, with stored: [HeldRecordingPoint]) -> [HeldRecordingPoint] {
        var result = stored
        var near: [[HeldRecordingPoint]] = []
        if reaches(first) {
            near = routes.filter { route in
                guard let start = route.first, let end = route.last else { return false }
                return start.milliseconds <= last && end.milliseconds >= first
            }
        }
        if !near.isEmpty {
            let earlier = near.joined().filter { $0.milliseconds >= first && $0.milliseconds <= last }
            result = (stored + earlier).sorted { $0.milliseconds < $1.milliseconds }
        }
        guard !lineStarts.isEmpty else { return result }
        for index in result.indices where lineStarts.contains(result[index].milliseconds) {
            result[index].breakBefore = true
        }
        return result
    }
}

/// Builds an `ImportPreview` route by route. `seen` starts with what earlier files of the same preview would store.
struct ImportPreviewTally {
    private(set) var preview = ImportPreview()
    private(set) var seen: PreviewedPoints

    init(seen: PreviewedPoints = PreviewedPoints()) {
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
        guard let span = RecordingCut.span(of: points) else { return }
        let stored = try await previewer.heldPoints(of: origin.source, from: span.lowerBound, through: span.upperBound)
        let cut = RecordingCut(points, beside: seen.points(
            from: span.lowerBound.epochMilliseconds, through: span.upperBound.epochMilliseconds, with: stored))
        preview.overlapping += cut.overlapping
        guard !cut.points.isEmpty else { return }
        let r = try await previewer.preview(cut.points, origin: origin, endOfStream: true, excluding: seen.keys)
        preview.receipt.stored += r.receipt.stored
        preview.receipt.droppedInZone += r.receipt.droppedInZone
        preview.receipt.droppedByTombstone += r.receipt.droppedByTombstone
        preview.receipt.duplicates += r.receipt.duplicates
        seen.add(cut, stored: r.keys)
    }

    mutating func addUnreadable() { preview.unreadable += 1 }

    mutating func addAssumedZone() { preview.assumedZone += 1 }
}
