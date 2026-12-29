import Foundation

/// The `ZoneFiltering` implementation (interfaces 1 and 3 of docs/api/hub-v1.md).
///
/// Walks a time-ordered stream one raw edge at a time. Raw points inside the union of the zones are
/// dropped; a raw edge that enters, leaves or crosses the union yields synthetic rim points (the
/// re-entry one with `breakBefore`); `keep` is set on every point that, or whose raw edge to a
/// neighbour, lies within `Contract.keepMarginMetres` of a zone. The last outside point waits in
/// `ZoneFilterState.held` until its successor's raw edge is known. `finish` releases it and starts a
/// fresh stream: no raw edge is drawn from before a `finish` to after it, nor across a point with
/// `breakBefore` or a gap over `Contract.segmentGapSeconds`.
public struct ZoneFilter: ZoneFiltering {
    public init() {}

    public func filter(_ points: [Point], zones: [ZoneCircle], state: inout ZoneFilterState) -> [Point] {
        let circles = ZoneSet(circles: zones).circles
        var out: [Point] = []
        for p in points {
            if let prev = state.previousRaw,
               p.breakBefore || Contract.exceedsSegmentGap(from: prev.timestamp, to: p.timestamp) {
                // A segment break or a sampling gap: no raw edge joins the two, so no rim point or line
                // crosses it (#12). The held point is released under the current zones and this point starts
                // a fresh stream; a break on a point that is then hidden passes to the next one emitted.
                if let h = state.held, !Self.isInside(h, circles) { out.append(h) }
                state = ZoneFilterState()
            }
            let inside = circles.contains { Self.gap(of: p.coordinate, to: $0) < 0 }
            let pointNear = circles.contains { Self.gap(of: p.coordinate, to: $0) <= Contract.keepMarginMetres }
            var candidate = p
            candidate.keep = p.keep || pointNear
            // A break owed with no position kept (`withoutInterior`, a dropped held fix): the next point emitted carries it.
            if state.previousRaw == nil, state.previousRawInside, !inside { candidate.breakBefore = true }
            if let prev = state.previousRaw {
                let edge = Self.analyse(from: prev.coordinate, to: p.coordinate, circles: circles)
                // The zones may have changed since the previous call (an edit): the held point and the
                // inside flag were computed against the old ones, so judge the previous point again.
                let prevInside = state.previousRawInside || circles.contains { Self.gap(of: prev.coordinate, to: $0) < 0 }
                if var h = state.held, !Self.isInside(h, circles) {
                    h.keep = h.keep || edge.near
                    out.append(h)
                }
                let breakPending = Self.emitRims(
                    on: (prev, p), intervals: edge.intervals, circles: circles, breakOwed: prevInside, into: &out)
                if !inside {
                    candidate.keep = candidate.keep || edge.near
                    if breakPending { candidate.breakBefore = true }
                }
            }
            // An interior fix never enters the state, which sinks persist (#89): the next raw edge starts from
            // the centre of the zone that hid it, which is already stored with the zone, and still carries the break.
            var raw = p
            if inside, let anchor = Self.anchor(for: p.coordinate, in: circles) { raw = Self.anchored(p, at: anchor) }
            state.previousRaw = raw
            state.previousRawInside = inside
            state.held = inside ? nil : candidate
        }
        return out
    }

    /// Appends the rim points of the raw edge `prev`-`p` to `out`; returns whether a break is still owed to the
    /// next point emitted. A hidden point lies between the last emitted point and the next one, whichever zones
    /// hid it: the next point this edge emits carries the break.
    private static func emitRims(
        on edge: (from: Point, to: Point), intervals: [(Double, Double)], circles: [ZoneCircle], breakOwed: Bool,
        into out: inout [Point]
    ) -> Bool {
        let (prev, p) = edge
        var breakPending = breakOwed
        func emit(_ point: Point) {
            var point = point
            if breakPending { point.breakBefore = true }
            // A rim point has the time of the edge and the offset of one end, so at the first or last day of the
            // calendar it can have no date although both ends do. It is left out, and its break passes on too.
            guard point.hasDay else {
                breakPending = point.breakBefore
                return
            }
            // Sinks key a point by millisecond and source and keep the first: a rim point that shares the key of
            // the point before it would be dropped with the break it carries, so the break passes to the next
            // point emitted instead (#93).
            if let last = out.last, last.source == point.source,
               last.timestamp.epochMilliseconds == point.timestamp.epochMilliseconds {
                breakPending = point.breakBefore
                return
            }
            breakPending = false
            out.append(point)
        }
        for (start, end) in intervals {
            if start > 0 { emit(rimPoint(t: start, from: prev, to: p, circles: circles, entry: false)) }
            breakPending = true
            if end < 1 { emit(rimPoint(t: end, from: prev, to: p, circles: circles, entry: true)) }
        }
        return breakPending
    }

    public func finish(zones: [ZoneCircle], state: inout ZoneFilterState) -> [Point] {
        // The zones may have changed since the point was held: judge it against the current ones.
        let circles = ZoneSet(circles: zones).circles
        let released = state.held.flatMap { Self.isInside($0, circles) ? nil : [$0] } ?? []
        state = ZoneFilterState()
        return released
    }

    // MARK: Geometry

    /// What the state keeps of interior fix `p`: its time, offset, source and break at `anchor`, with altitude
    /// nil and accuracy, speed and course -1 (unknown), so none of the fix's own readings are stored.
    static func anchored(_ p: Point, at anchor: Coordinate) -> Point {
        Point(timestamp: p.timestamp, utcOffsetMinutes: p.utcOffsetMinutes, latitude: anchor.latitude,
              longitude: anchor.longitude, altitude: nil, horizontalAccuracy: -1, speed: -1, course: -1,
              source: p.source, breakBefore: p.breakBefore)
    }

    /// The centre of the circle `c` lies deepest in, or nil when it lies in none.
    static func anchor(for c: Coordinate, in circles: [ZoneCircle]) -> Coordinate? {
        circles.map { (circle: $0, gap: gap(of: c, to: $0)) }
            .filter { $0.gap < 0 }
            .min { $0.gap < $1.gap }?.circle.centre
    }

    private static func isInside(_ point: Point, _ circles: [ZoneCircle]) -> Bool {
        circles.contains { gap(of: point.coordinate, to: $0) < 0 }
    }

    /// Metres from the circle's rim to the point: negative inside.
    private static func gap(of c: Coordinate, to circle: ZoneCircle) -> Double {
        ZoneGeometry.distance(from: circle.centre, to: c) - circle.radiusMetres
    }

    /// Whether the raw edge is within the keep margin of a circle, and the merged parameter intervals
    /// `(start, end)` in 0...1 along the edge that lie inside the union of the circles it crosses.
    private static func analyse(from a: Coordinate, to b: Coordinate, circles: [ZoneCircle])
        -> (near: Bool, intervals: [(Double, Double)]) {
        var near = false
        var raw: [(Double, Double)] = []
        for circle in circles {
            let (pa, pb) = ZoneGeometry.edge(from: a, to: b, around: circle.centre)
            let dx = pb.x - pa.x
            let dy = pb.y - pa.y
            let len2 = dx * dx + dy * dy
            let r = circle.radiusMetres
            let tClosest = len2 > 0 ? min(max(-(pa.x * dx + pa.y * dy) / len2, 0), 1) : 0
            let minDist = hypot(pa.x + tClosest * dx, pa.y + tClosest * dy)
            let edgeGap = minDist - r
            if edgeGap <= Contract.keepMarginMetres { near = true }
            guard len2 > 0 else { continue }
            let aIn = hypot(pa.x, pa.y) < r
            let bIn = hypot(pb.x, pb.y) < r
            if !aIn && !bIn && edgeGap > -Contract.rimToleranceMetres { continue }
            let qb = 2 * (pa.x * dx + pa.y * dy)
            let disc = qb * qb - 4 * len2 * (pa.x * pa.x + pa.y * pa.y - r * r)
            guard disc > 0 else { continue }
            let root = disc.squareRoot()
            let s = max((-qb - root) / (2 * len2), 0)
            let e = min((-qb + root) / (2 * len2), 1)
            if e > s { raw.append((s, e)) }
        }
        var merged: [(Double, Double)] = []
        for iv in raw.sorted(by: { $0.0 < $1.0 }) {
            if let last = merged.last, iv.0 <= last.1 {
                merged[merged.count - 1].1 = max(last.1, iv.1)
            } else {
                merged.append(iv)
            }
        }
        return (near, merged)
    }

    /// A synthetic rim point at parameter `t` of the raw edge `from`-`to`, nudged by millimetres along
    /// the edge until no circle contains it. An `entry` point (the track re-enters the outside) takes
    /// its fields from `to` and carries the break; an exit point takes them from `from`. Time is
    /// interpolated along the edge.
    private static func rimPoint(t: Double, from: Point, to: Point, circles: [ZoneCircle], entry: Bool) -> Point {
        let direction: Double = entry ? 1 : -1
        let length = Geo.haversine(from.coordinate, to.coordinate)
        let step = length > 0 ? 0.001 / length : 0
        var u = t
        func coordinate(at u: Double) -> Coordinate {
            ZoneGeometry.point(at: u, from: from.coordinate, to: to.coordinate)
        }
        var tries = 0
        while step > 0, tries < 2000, circles.contains(where: { gap(of: coordinate(at: u), to: $0) < 0 }) {
            u = min(max(u + direction * step, 0), 1)
            tries += 1
        }
        let c = coordinate(at: u)
        let t0 = from.timestamp.epochMilliseconds
        let t1 = to.timestamp.epochMilliseconds
        var p = entry ? to : from
        p.latitude = c.latitude
        p.longitude = c.longitude
        p.timestamp = Date(epochMilliseconds: t0 + Int64((Double(t1 - t0) * u).rounded()))
        p.event = nil
        p.synthetic = true
        p.breakBefore = entry
        p.keep = true
        return p
    }
}
