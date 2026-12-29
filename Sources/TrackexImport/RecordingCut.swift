import Foundation
import TrackexCore
import TrackexStore

/// One route or track without the part that overlaps a recording of the same source that is held already. Two
/// recordings of one trip (a Watch workout and another app's, or two GPX files) would otherwise be sorted into one
/// line that jumps from one to the other at every point, and the day's distance would be several times the real one.
///
/// The recording that is held stays. A point of the new one is left out where it falls inside a line already drawn,
/// or at the very time of a held point in another place. What is left starts a line of its own wherever the held
/// recording lies between, so a route that overlaps from end to end is left out whole and one that runs on after the
/// held one adds only its own part. A point held already at the same time and place is the same recording read
/// again: it passes, and counts as a duplicate.
struct RecordingCut: Sendable {
    /// The points to commit, in the order given.
    private(set) var points: [Point] = []
    /// Points left out because another recording is held there.
    private(set) var overlapping = 0
    /// Times of the points that are held already, at the same place.
    private(set) var repeated: Set<Int64> = []
    /// Held points that a kept point now stands just before and that have no break of their own yet.
    private(set) var lines: [LineStart] = []
    /// Their times.
    var lineStarts: [Int64] { lines.map(\.milliseconds) }

    struct LineStart: Sendable, Hashable {
        var milliseconds: Int64
        /// The place in `points` of the first kept point, in that order, that would be joined to it. The break is
        /// written no later than that point, so an import stopped after any block has joined nothing to it.
        var writtenWith: Int
    }

    private static let gapMilliseconds = Int64(Contract.segmentGapSeconds * 1000)
    /// About 10 cm: the same reading, after any rounding on its way through a file.
    private static let samePlaceDegrees = 0.000_001

    /// The time in which held points matter to `points`: their own, and one segment gap on either side.
    static func span(of points: [Point]) -> ClosedRange<Date>? {
        guard let first = points.map(\.timestamp).min(), let last = points.map(\.timestamp).max() else { return nil }
        return first.addingTimeInterval(-Contract.segmentGapSeconds)...last.addingTimeInterval(Contract.segmentGapSeconds)
    }

    /// `held` has the points of the same source around `points` (`span`), oldest first.
    init(_ points: [Point], beside held: [HeldRecordingPoint]) {
        guard !held.isEmpty else {
            self.points = points
            return
        }
        var kept = points.map(Optional.some)
        let order = points.indices.sorted { (points[$0].timestamp, $0) < (points[$1].timestamp, $1) }
        var next = 0
        // The latest point of this recording that is, or will be, stored.
        var previous: Int64?
        // The held line that starts just after the last kept point, and the lowest index of the points that lead to it.
        var following: Int64?
        var leading = 0
        var starts: [(milliseconds: Int64, index: Int)] = []
        for index in order {
            let point = points[index]
            let time = point.timestamp.epochMilliseconds
            while next < held.count, held[next].milliseconds < time { next += 1 }
            let before = next > 0 ? held[next - 1] : nil
            let after = next < held.count ? held[next] : nil
            switch Self.place(of: point, between: before, and: after) {
            case .overlapping:
                kept[index] = nil
                overlapping += 1
            case .repeated:
                repeated.insert(time)
                // The held line starting here is this recording's own.
                if following == time { following = nil }
                previous = time
            case .free:
                if let before, before.milliseconds > previous ?? .min { kept[index]?.breakBefore = true }
                if let start = following, start < time { starts.append((start, leading)) }
                let next = after.flatMap { Self.joins($0, after: time) ? $0.milliseconds : nil }
                leading = next == following ? min(leading, index) : index
                following = next
                previous = time
            }
        }
        if let following { starts.append((following, leading)) }
        self.points = kept.compactMap { $0 }
        lines = Self.lineStarts(starts, over: kept)
    }

    /// The line starts, each placed where the first point that leads to it stands among those `kept`.
    private static func lineStarts(_ starts: [(milliseconds: Int64, index: Int)], over kept: [Point?]) -> [LineStart] {
        guard !starts.isEmpty else { return [] }
        // Where each point of the input stands among the kept ones.
        var places: [Int] = []
        places.reserveCapacity(kept.count)
        var place = 0
        for point in kept {
            places.append(place)
            if point != nil { place += 1 }
        }
        return starts.map { LineStart(milliseconds: $0.milliseconds, writtenWith: places[$0.index]) }
    }

    private enum Place { case free, repeated, overlapping }

    /// Where `point` falls beside the held points around it: `after` is the first one at its time or later.
    private static func place(of point: Point, between before: HeldRecordingPoint?, and after: HeldRecordingPoint?) -> Place {
        guard let after else { return .free }
        if after.milliseconds == point.timestamp.epochMilliseconds { return isSamePlace(after, point) ? .repeated : .overlapping }
        return before.map { joins(after, after: $0.milliseconds) } == true ? .overlapping : .free
    }

    /// Whether a line leads to `point` from one of its source at `earlier`, with none between.
    private static func joins(_ point: HeldRecordingPoint, after earlier: Int64) -> Bool {
        !point.breakBefore && point.milliseconds - earlier <= gapMilliseconds
    }

    private static func isSamePlace(_ held: HeldRecordingPoint, _ point: Point) -> Bool {
        abs(held.latitude - point.latitude) <= samePlaceDegrees && abs(held.longitude - point.longitude) <= samePlaceDegrees
    }

    /// `points` cut against what `sink` holds now, ready to commit to it. Only reads: the line starts go with the
    /// points and are written by their commit. Runs in a task of its own, so a cancel of the import never ends it
    /// part way. A sink that cannot say what it holds takes the points as they are.
    static func committing(_ points: [Point], source: PointSource, to sink: any PointSink) async throws -> CommittingCut {
        guard let recordings = sink as? any RecordingSink, let span = span(of: points) else {
            return CommittingCut(RecordingCut(points, beside: []))
        }
        return try await Task {
            let held = try await recordings.heldPoints(of: source, from: span.lowerBound, through: span.upperBound)
            return CommittingCut(RecordingCut(points, beside: held))
        }.value
    }
}

/// A `RecordingCut` as an import commits it.
struct CommittingCut: Sendable {
    let points: CutBatch
    let overlapping: Int

    init(_ cut: RecordingCut) {
        points = CutBatch(points: cut.points, lines: cut.lines)
        overlapping = cut.overlapping
    }
}

/// Points to commit together with the line starts they need, so neither is written without the other.
struct CutBatch: Sendable {
    let points: [Point]
    let lines: [RecordingCut.LineStart]

    var count: Int { points.count }
    var isEmpty: Bool { points.isEmpty }

    /// The points in `range` and the line starts written with one of them.
    func block(_ range: Range<Int>) -> CutBatch {
        CutBatch(
            points: Array(points[range]),
            lines: lines.filter { range.contains($0.writtenWith) }.map {
                RecordingCut.LineStart(milliseconds: $0.milliseconds, writtenWith: $0.writtenWith - range.lowerBound)
            })
    }

    /// Commits to `sink`, under `rules` when it can check them. A `LineCommittingSink` writes the line starts in the
    /// same transaction; another `RecordingSink` gets them only after it has accepted the points.
    func commit(
        to sink: any PointSink, origin: PointOrigin, endOfStream: Bool, rules: StoreRulesRevision?
    ) async throws -> PointSinkReceipt {
        let times = lines.map(\.milliseconds)
        if !times.isEmpty, let atomic = sink as? any LineCommittingSink {
            return try await atomic.commit(
                points, origin: origin, endOfStream: endOfStream, startingLines: times, rules: rules)
        }
        let receipt: PointSinkReceipt
        if let rules, let checked = sink as? any RulesCheckedSink {
            receipt = try await checked.commit(points, origin: origin, endOfStream: endOfStream, rules: rules)
        } else {
            receipt = try await sink.commit(points, origin: origin, endOfStream: endOfStream)
        }
        if !times.isEmpty, let recordings = sink as? any RecordingSink {
            try await recordings.startLines(of: origin.source, at: times)
        }
        return receipt
    }
}

extension PointSink {
    func commit(_ batch: CutBatch, origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        try await batch.commit(to: self, origin: origin, endOfStream: endOfStream, rules: nil)
    }
}

extension RulesCheckedSink {
    func commit(
        _ batch: CutBatch, origin: PointOrigin, endOfStream: Bool, rules: StoreRulesRevision
    ) async throws -> PointSinkReceipt {
        try await batch.commit(to: self, origin: origin, endOfStream: endOfStream, rules: rules)
    }
}
