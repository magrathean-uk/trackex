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
    /// Times of held points that a kept point now stands just before and that have no break of their own yet.
    private(set) var lineStarts: [Int64] = []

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
        // The held line that starts just after the last kept point.
        var following: Int64?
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
                if let start = following, start < time { lineStarts.append(start) }
                following = after.flatMap { Self.joins($0, after: time) ? $0.milliseconds : nil }
                previous = time
            }
        }
        if let following { lineStarts.append(following) }
        self.points = kept.compactMap { $0 }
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

    /// `points` cut against what `sink` holds now, ready to commit to it. Runs in a task of its own, so a cancel of
    /// the import never ends it part way. A sink that cannot say what it holds takes the points as they are.
    static func committing(_ points: [Point], source: PointSource, to sink: any PointSink) async throws -> RecordingCut {
        guard let recordings = sink as? any RecordingSink, let span = span(of: points) else {
            return RecordingCut(points, beside: [])
        }
        return try await Task {
            let held = try await recordings.heldPoints(of: source, from: span.lowerBound, through: span.upperBound)
            let cut = RecordingCut(points, beside: held)
            // Before the commit: the break changes nothing that is drawn now, so an import that ends here leaves no trace.
            if !cut.lineStarts.isEmpty { try await recordings.startLines(of: source, at: cut.lineStarts) }
            return cut
        }.value
    }
}
