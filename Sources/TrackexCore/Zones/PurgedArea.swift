import Foundation

/// A deleted area (an area tombstone) as the views apply it: its circle clips what was recorded before the
/// deletion, on the map, the day screen and in export, and never what was recorded later, so a route through the
/// area after its zone was removed is shown (#75).
public struct PurgedArea: Sendable, Hashable {
    public var circle: ZoneCircle
    public var deletedAt: Date
    /// Phone time of the hub's confirmation; nil while the hub has not confirmed the deletion.
    public var confirmedAt: Date?

    public init(circle: ZoneCircle, deletedAt: Date, confirmedAt: Date?) {
        self.circle = circle
        self.deletedAt = deletedAt
        self.confirmedAt = confirmedAt
    }

    /// Inside the circle and recorded before the deletion.
    public func covers(_ point: Point) -> Bool {
        point.timestamp < deletedAt && ZoneSet(circles: [circle]).contains(point)
    }

    /// Whether a value read at `fetchedAt` may still show what the deletion removed: the hub had not confirmed it
    /// by then. A value read after the confirmation already reflects it, and what it shows was recorded later.
    public func applies(toValueFetchedAt fetchedAt: Date) -> Bool {
        guard let confirmedAt else { return true }
        return confirmedAt >= fetchedAt
    }

    /// Whether `day` can hold points recorded before the deletion: it starts before `deletedAt` at the latest
    /// possible offset, UTC+14.
    public func mayHoldEarlierPoints(_ day: LocalDay) -> Bool {
        day <= Self.latestDay(of: deletedAt)
    }

    /// The local date of `instant` at UTC+14, the latest local date any device can have there.
    public static func latestDay(of instant: Date) -> LocalDay {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 14 * 3600)!
        let c = calendar.dateComponents([.year, .month, .day], from: instant)
        return LocalDay(year: c.year!, month: c.month!, day: c.day!)!
    }

    /// Track days of a value read at `fetchedAt` (lines carry no timestamps) with every area that applies to the
    /// value cut out of each day that can hold points recorded before it. Geometry read before a purge thus loses
    /// the purged interior even after the area's zone is removed; days and replies after it are left alone. A day in
    /// `dayFetchedAt` was read at that time instead (a saved day merged into a fresher value).
    public static func clip(
        _ days: [DayTrack], fetchedAt: Date, dayFetchedAt: [LocalDay: Date] = [:], areas: [PurgedArea]
    ) -> [DayTrack] {
        guard !areas.isEmpty else { return days }
        return days.compactMap { day in
            let read = dayFetchedAt[day.date] ?? fetchedAt
            let circles = areas.filter { $0.applies(toValueFetchedAt: read) && $0.mayHoldEarlierPoints(day.date) }
                .map(\.circle)
            guard !circles.isEmpty else { return day }
            var clipped = day
            clipped.lines = day.lines.flatMap { $0.clipped(outside: circles) }
            return clipped.lines.isEmpty ? nil : clipped
        }
    }

    /// Points in time order with every covered one dropped, each kept point next to a cut flagged (`cutBefore`,
    /// `cutAfter`) so a route end made by the deletion is not taken for a real one. The next kept point of a source after a dropped one
    /// starts a new segment, as does one whose edge from its predecessor passes inside an area while both are older
    /// than its deletion, so no line is drawn through a purged interior. Idempotent.
    public static func scrub(_ points: [Point], areas: [PurgedArea]) -> [Point] {
        guard !areas.isEmpty else { return points }
        var droppedBefore = Set<PointSource>()
        var previous: [PointSource: Int] = [:]
        var kept: [Point] = []
        for point in points {
            if areas.contains(where: { $0.covers(point) }) {
                droppedBefore.insert(point.source)
                if let index = previous[point.source] { kept[index].cutAfter = true }
                continue
            }
            var next = point
            if droppedBefore.remove(point.source) != nil {
                next.breakBefore = true
                next.cutBefore = true
            }
            if let index = previous[point.source], case let before = kept[index], areas.contains(where: { area in
                before.timestamp < area.deletedAt && point.timestamp < area.deletedAt
                    && CircleClip.crosses(from: before.coordinate, to: point.coordinate, circle: area.circle)
            }) {
                next.breakBefore = true
                next.cutBefore = true
                kept[index].cutAfter = true
            }
            previous[point.source] = kept.count
            kept.append(next)
        }
        return kept
    }

    /// The circles that clip `point`: `zones`, plus every area recorded after it.
    public static func circles(for point: Point, zones: [ZoneCircle], areas: [PurgedArea]) -> [ZoneCircle] {
        zones + areas.filter { point.timestamp < $0.deletedAt }.map(\.circle)
    }
}

extension TrackLine {
    /// The parts of this line outside every circle (`CircleClip.outside`); a line the circles cut carries them in
    /// `cutAt`, so the renderer ends it flat at the rim and lights nothing inside (APP-06).
    public func clipped(outside circles: [ZoneCircle]) -> [TrackLine] {
        guard !circles.isEmpty else { return [self] }
        let pieces = CircleClip.outside(coordinates, circles: circles)
        if pieces == [coordinates] { return [self] }
        return pieces.map { piece in
            var line = self
            line.coordinates = piece
            line.cutAt += circles.filter { !line.cutAt.contains($0) }
            return line
        }
    }
}
