import Foundation
import TrackexCore
import TrackexStore

/// Applies the phone's permanent tombstones to history replies (interface 8). Every function is
/// idempotent, so cached pages can be scrubbed again on every read as tombstones accumulate.
///
/// Day detail points carry timestamps, so a point is dropped exactly when a tombstone covers it
/// (`PointSink`'s rule). Day summaries and track lines carry no timestamps; they are judged by the
/// time their request was sent: a tombstone applies unless the hub confirmed the deletion before
/// that request, in which case the reply already reflects it and anything it shows was recorded later.
struct TombstoneScrub: Sendable {
    let tombstones: [HistoryTombstone]

    // MARK: Days list

    func days(_ page: PageRecord<DaySummaryRecord>) -> PageRecord<DaySummaryRecord> {
        var page = page
        page.items.removeAll { hidesDay($0.date, requestedAt: page.requestedAt) }
        return page
    }

    // MARK: Track pages

    func tracks(_ page: PageRecord<DayTrackRecord>) -> PageRecord<DayTrackRecord> {
        var page = page
        page.items = page.items.compactMap { track in
            guard !hidesDay(track.date, requestedAt: page.requestedAt) else { return nil }
            let circles = areaClips(for: track.date, requestedAt: page.requestedAt)
            guard !circles.isEmpty else { return track }
            var clipped = track
            clipped.lines = track.lines.flatMap { line in
                CircleClip.outside(line.coordinates, circles: circles).map { pieceCoordinates in
                    var piece = line
                    piece.coordinates = pieceCoordinates
                    return piece
                }
            }
            return clipped.lines.isEmpty ? nil : clipped
        }
        return page
    }

    /// Circles of area tombstones that clip `day`: the day can hold points older than `deleted_at`
    /// (it starts before `deleted_at` at the latest possible offset, UTC+14) and the hub had not
    /// confirmed the deletion when the request was sent.
    func areaClips(for day: LocalDay, requestedAt: Date) -> [ZoneCircle] {
        tombstones.compactMap { tombstone in
            guard case let .area(circle) = tombstone.target,
                  tombstone.applies(toReplyRequestedAt: requestedAt),
                  day <= Self.latestDay(of: tombstone.deletedAt)
            else { return nil }
            return circle
        }
    }

    private func hidesDay(_ day: LocalDay, requestedAt: Date) -> Bool {
        tombstones.contains { $0.target == .day(day) && $0.applies(toReplyRequestedAt: requestedAt) }
    }

    /// The local date of `instant` at UTC+14, the latest local date any device can have there.
    static func latestDay(of instant: Date) -> LocalDay {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 14 * 3600)!
        let c = calendar.dateComponents([.year, .month, .day], from: instant)
        return LocalDay(year: c.year!, month: c.month!, day: c.day!)!
    }

    // MARK: Day detail

    /// Drops every covered point, in reply order across all pages. Like the hub's delete-area
    /// (interface 5), the next remaining point of the same source after a dropped one gets
    /// `break_before`, as does one whose raw edge from its predecessor crosses a deleted circle
    /// while both are older than that circle's `deleted_at`, so no line is drawn through it.
    func detail(_ pages: [PageRecord<Point>]) -> [PageRecord<Point>] {
        var droppedBefore = Set<PointSource>()
        var previous: [PointSource: Point] = [:]
        return pages.map { page in
            var page = page
            page.items = page.items.compactMap { point in
                if tombstones.contains(where: { $0.covers(point) }) {
                    droppedBefore.insert(point.source)
                    return nil
                }
                var kept = point
                if droppedBefore.remove(point.source) != nil || crossesDeletedArea(from: previous[point.source], to: point) {
                    kept.breakBefore = true
                }
                previous[point.source] = kept
                return kept
            }
            return page
        }
    }

    /// Points the phone has not uploaded yet, minus any a tombstone covers.
    func pending(_ points: [Point]) -> [Point] {
        points.filter { point in !tombstones.contains { $0.covers(point) } }
    }

    private func crossesDeletedArea(from previous: Point?, to point: Point) -> Bool {
        guard let previous else { return false }
        return tombstones.contains { tombstone in
            guard case let .area(circle) = tombstone.target,
                  previous.timestamp < tombstone.deletedAt, point.timestamp < tombstone.deletedAt
            else { return false }
            return CircleClip.crosses(from: previous.coordinate, to: point.coordinate, circle: circle)
        }
    }
}

/// Cuts polylines at circles in the equirectangular projection around each circle's centre
/// (hub-v1 geometry definitions): inside is a gap below zero, so a point on the rim is outside.
enum CircleClip {
    /// The parts of `line` outside every circle, each with at least two coordinates. A cut adds the
    /// rim point where the line leaves or enters a circle.
    static func outside(_ line: [Coordinate], circles: [ZoneCircle]) -> [[Coordinate]] {
        circles.reduce([line]) { pieces, circle in pieces.flatMap { outside($0, circle: circle) } }
    }

    static func outside(_ line: [Coordinate], circle: ZoneCircle) -> [[Coordinate]] {
        guard let first = line.first else { return [] }
        let projection = Projection(circle: circle)
        var pieces: [[Coordinate]] = []
        var current: [Coordinate] = projection.isInside(first) ? [] : [first]
        func flush() {
            if current.count >= 2 { pieces.append(current) }
            current = []
        }
        for (a, b) in zip(line, line.dropFirst()) {
            if let (enter, leave) = projection.insideInterval(from: a, to: b) {
                if enter > 0 { current.append(projection.point(at: enter, from: a, to: b)) }
                flush()
                if leave < 1 { current = [projection.point(at: leave, from: a, to: b), b] }
            } else {
                current.append(b)
            }
        }
        flush()
        return pieces
    }

    /// Whether the straight edge from `a` to `b` passes inside the circle.
    static func crosses(from a: Coordinate, to b: Coordinate, circle: ZoneCircle) -> Bool {
        Projection(circle: circle).insideInterval(from: a, to: b) != nil
    }

    private struct Projection {
        let circle: ZoneCircle
        let metresPerDegreeLat: Double
        let metresPerDegreeLon: Double

        init(circle: ZoneCircle) {
            self.circle = circle
            metresPerDegreeLat = Contract.earthRadiusMetres * .pi / 180
            metresPerDegreeLon = metresPerDegreeLat * cos(circle.centre.latitude * .pi / 180)
        }

        func xy(_ c: Coordinate) -> (x: Double, y: Double) {
            ((c.longitude - circle.centre.longitude) * metresPerDegreeLon,
             (c.latitude - circle.centre.latitude) * metresPerDegreeLat)
        }

        func isInside(_ c: Coordinate) -> Bool {
            let p = xy(c)
            return hypot(p.x, p.y) - circle.radiusMetres < 0
        }

        /// The parameter range in (0, 1) where the edge is strictly inside the circle, or nil.
        func insideInterval(from a: Coordinate, to b: Coordinate) -> (enter: Double, leave: Double)? {
            let p = xy(a)
            let q = xy(b)
            let dx = q.x - p.x
            let dy = q.y - p.y
            let qa = dx * dx + dy * dy
            let qb = 2 * (p.x * dx + p.y * dy)
            let qc = p.x * p.x + p.y * p.y - circle.radiusMetres * circle.radiusMetres
            if qa == 0 { return qc < 0 ? (0, 1) : nil }
            let discriminant = qb * qb - 4 * qa * qc
            guard discriminant > 0 else { return nil }
            let root = discriminant.squareRoot()
            let enter = max(0, (-qb - root) / (2 * qa))
            let leave = min(1, (-qb + root) / (2 * qa))
            return enter < leave ? (enter, leave) : nil
        }

        func point(at t: Double, from a: Coordinate, to b: Coordinate) -> Coordinate {
            Coordinate(
                latitude: a.latitude + (b.latitude - a.latitude) * t,
                longitude: a.longitude + (b.longitude - a.longitude) * t)
        }
    }
}
