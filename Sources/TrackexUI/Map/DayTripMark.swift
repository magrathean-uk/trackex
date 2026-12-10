import Foundation
import TrackexCore

/// A8: one start or end mark of a trip on the Day map, with the circles it must keep clear of besides the zones.
public struct DayTripMark: Sendable, Hashable {
    public enum Kind: Sendable, Hashable { case start, end }
    public var kind: Kind
    public var coordinate: Coordinate
    public var keepClear: [ZoneCircle]

    public init(kind: Kind, coordinate: Coordinate, keepClear: [ZoneCircle] = []) {
        self.kind = kind
        self.coordinate = coordinate
        self.keepClear = keepClear
    }

    /// The marks of the route segments of `shown` (the points drawn, as `DayRoute.lines` cuts them): a start at a
    /// segment's first point and an end at its last, only where recording really started or ended. An end made by
    /// a deleted area (the next recorded point of its source purged, or the edge to it crossing the area) has no
    /// mark, and each mark keeps clear of every deleted area that applies to its point (recorded before it).
    static func marks(of shown: [Point], recorded: [Point], areas: [PurgedArea]) -> [DayTripMark] {
        struct Key: Hashable {
            var source: PointSource
            var time: Int64
            init(_ point: Point) { (source, time) = (point.source, point.timestamp.epochMilliseconds) }
        }
        var cutBefore = Set<Key>(), cutAfter = Set<Key>()
        if !areas.isEmpty {
            for run in Dictionary(grouping: recorded, by: \.source).values {
                let sorted = run.sorted { $0.timestamp < $1.timestamp }
                for (a, b) in zip(sorted, sorted.dropFirst()) where areas.contains(where: { area in
                    area.covers(a) || area.covers(b) || (b.timestamp < area.deletedAt
                        && CircleClip.crosses(from: a.coordinate, to: b.coordinate, circle: area.circle))
                }) {
                    cutAfter.insert(Key(a))
                    cutBefore.insert(Key(b))
                }
            }
        }
        func mark(_ kind: Kind, _ point: Point) -> DayTripMark {
            DayTripMark(
                kind: kind, coordinate: point.coordinate,
                keepClear: areas.filter { point.timestamp < $0.deletedAt }.map(\.circle))
        }
        var marks: [DayTripMark] = []
        for segment in DayRoute.segments(of: shown) where segment.count >= 2 {
            guard let first = segment.first, let last = segment.last else { continue }
            // The read's scrub flags the ends it made (APP-01), which the recorded points no longer show once the
            // read came back scrubbed: a deleted detour can leave both ends on the same side of the area.
            if !first.cutBefore, !cutBefore.contains(Key(first)) { marks.append(mark(.start, first)) }
            if !last.cutAfter, !cutAfter.contains(Key(last)) { marks.append(mark(.end, last)) }
        }
        return marks
    }
}
