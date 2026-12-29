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
        clip(days, fetchedAt: fetchedAt, dayFetchedAt: dayFetchedAt, areas: areas, latestDay: latestDay(of:))
    }

    /// `latestDay` is asked at most once per area, and only for an area that applies to some day's value.
    static func clip(
        _ days: [DayTrack], fetchedAt: Date, dayFetchedAt: [LocalDay: Date], areas: [PurgedArea],
        latestDay: (Date) -> LocalDay
    ) -> [DayTrack] {
        guard !areas.isEmpty else { return days }
        var cutOffs = [LocalDay?](repeating: nil, count: areas.count)
        return days.compactMap { day in
            let read = dayFetchedAt[day.date] ?? fetchedAt
            var circles: [ZoneCircle] = []
            for (index, area) in areas.enumerated() where area.applies(toValueFetchedAt: read) {
                let cutOff = cutOffs[index] ?? latestDay(area.deletedAt)
                cutOffs[index] = cutOff
                if day.date <= cutOff { circles.append(area.circle) }
            }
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
    /// `cutAt`, so the renderer ends it flat at the rim and lights nothing inside (APP-06). A line they leave whole
    /// still carries those it comes near (`masked(by:)`): passing just outside a rim, or a piece an earlier clip
    /// already ended there, its core, halo or cap would otherwise reach inside.
    public func clipped(outside circles: [ZoneCircle]) -> [TrackLine] {
        guard !circles.isEmpty else { return [self] }
        let pieces = CircleClip.outside(coordinates, circles: circles)
        if pieces == [coordinates] { return [masked(by: circles)] }
        return pieces.map { piece in
            var line = self
            line.coordinates = piece
            line.cutAt += circles.filter { !line.cutAt.contains($0) }
            return line
        }
    }

    /// Circles a line farther than this many radii from the rim keeps out of `cutAt`. The drawn halo reaches a few
    /// pixels past a line, so a line farther out lights a pixel inside only once the whole circle is under a pixel.
    public static let maskReachRadii = 10.0

    /// This line with every one of `circles` it comes within `maskReachRadii` of added to `cutAt`, so the renderer
    /// keeps its core, halo and caps out of them (APP-06). The caller passes only circles of areas deleted after
    /// the line was recorded.
    public func masked(by circles: [ZoneCircle]) -> TrackLine {
        let near = circles.filter { circle in !cutAt.contains(circle) && reaches(circle) }
        guard !near.isEmpty else { return self }
        var line = self
        line.cutAt += near
        return line
    }

    /// Whether the line's bounding box comes within `maskReachRadii` radii of the circle's rim. Longitudes are taken
    /// the short way round from the circle's centre, so a line across the antimeridian from it is measured as near
    /// as it is.
    private func reaches(_ circle: ZoneCircle) -> Bool {
        guard let first = coordinates.first else { return false }
        func short(_ c: Coordinate) -> Double { ZoneGeometry.unwrapped(c.longitude, near: circle.centre.longitude) }
        var south = first.latitude, north = first.latitude, west = short(first), east = west
        for c in coordinates.dropFirst() {
            let longitude = short(c)
            south = min(south, c.latitude)
            north = max(north, c.latitude)
            west = min(west, longitude)
            east = max(east, longitude)
        }
        let nearest = Coordinate(
            latitude: min(max(circle.centre.latitude, south), north),
            longitude: min(max(circle.centre.longitude, west), east))
        return Geo.haversine(circle.centre, nearest) <= circle.radiusMetres * (1 + Self.maskReachRadii)
    }
}
