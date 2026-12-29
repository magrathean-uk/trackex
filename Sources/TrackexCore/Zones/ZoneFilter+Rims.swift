import Foundation

extension ZoneFilter {
    /// One raw edge and the circles its rim points must stay outside.
    struct RimEdge {
        var from: Point
        var to: Point
        var circles: [ZoneCircle]
    }

    /// Appends the rim points of the raw edge to `out`; returns whether a break is still owed to the
    /// next point emitted. A hidden point lies between the last emitted point and the next one, whichever zones
    /// hid it: the next point this edge emits carries the break. With `endHidden` (its end is withheld) the last
    /// stretch outside leads only to a hidden point, so no re-entry point is made for it.
    static func emitRims(
        on edge: RimEdge, intervals: [(Double, Double)], breakOwed: Bool, endHidden: Bool, into out: inout [Point]
    ) -> Bool {
        var breakPending = breakOwed
        func emit(_ point: Point?) {
            // No valid place for it outside every zone: the break it would carry stays owed.
            guard var point else { return }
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
        for (index, (start, end)) in intervals.enumerated() {
            if start > 0 {
                let lower = index > 0 ? intervals[index - 1].1 : 0
                emit(rimPoint(t: start, within: lower...start, on: edge, entry: false))
            }
            breakPending = true
            let last = index == intervals.count - 1
            if end < 1, !(last && endHidden) {
                let upper = last ? 1 : intervals[index + 1].0
                emit(rimPoint(t: end, within: end...max(end, upper), on: edge, entry: true))
            }
        }
        return breakPending
    }

    /// Whether the raw edge is within the keep margin of a circle, and the merged parameter intervals
    /// `(start, end)` in 0...1 along the edge that lie inside the union of the circles it crosses.
    static func analyse(from a: Coordinate, to b: Coordinate, circles: [ZoneCircle])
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
            if let interval = interval(from: a, to: b, in: circle) { raw.append(interval) }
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

    /// The part of the edge, as parameters in 0...1, inside `circle`; nil when there is none.
    private static func interval(from a: Coordinate, to b: Coordinate, in circle: ZoneCircle) -> (Double, Double)? {
        let (pa, pb) = ZoneGeometry.edge(from: a, to: b, around: circle.centre)
        let dx = pb.x - pa.x
        let dy = pb.y - pa.y
        let len2 = dx * dx + dy * dy
        guard len2 > 0 else { return nil }
        let r = circle.radiusMetres
        let qb = 2 * (pa.x * dx + pa.y * dy)
        let disc = qb * qb - 4 * len2 * (pa.x * pa.x + pa.y * pa.y - r * r)
        guard disc > 0 else { return nil }
        let root = disc.squareRoot()
        let s = max((-qb - root) / (2 * len2), 0)
        let e = min((-qb + root) / (2 * len2), 1)
        return e > s ? (s, e) : nil
    }

    /// The nearest parameter to `t`, going forwards or backwards and staying within `range`, whose position is
    /// outside every circle (all of them, also one the edge only grazes); nil when there is none. It steps past
    /// each circle that holds the position, then by millimetres for what rounding leaves.
    private static func clearParameter(
        _ t: Double, forward: Bool, within range: ClosedRange<Double>, on edge: RimEdge
    ) -> Double? {
        let (from, to, circles) = (edge.from.coordinate, edge.to.coordinate, edge.circles)
        let length = Geo.haversine(from, to)
        let step = length > 0 ? 0.001 / length : 0
        let direction: Double = forward ? 1 : -1
        var u = t
        var nudge = step
        for _ in 0..<(circles.count * 2 + 32) {
            let c = ZoneGeometry.point(at: u, from: from, to: to)
            let holding = circles.filter { ZoneGeometry.distance(from: $0.centre, to: c) - $0.radiusMetres < 0 }
            if holding.isEmpty { return u }
            guard step > 0 else { return nil }
            let ends = holding.compactMap { interval(from: from, to: to, in: $0) }.map { forward ? $0.1 : $0.0 }
            let far = forward ? ends.max() : ends.min()
            if let far, (far - u) * direction > 0 {
                u = far + direction * step
            } else {
                u += direction * nudge
                nudge *= 2
            }
            guard range.contains(u) else { return nil }
        }
        return nil
    }

    /// A synthetic rim point at parameter `t` of the raw edge, moved along the edge until it is outside
    /// every circle. An `entry` point (the track re-enters the outside) takes its fields from `to` and carries the
    /// break; an exit point takes them from `from`. Time is interpolated along the edge, and lies strictly between
    /// the two ends: their own keys belong to real points, which a rim point must never displace, also when the
    /// stream is delivered in parts. Nil when there is no such place or time.
    private static func rimPoint(t: Double, within range: ClosedRange<Double>, on edge: RimEdge, entry: Bool) -> Point? {
        guard let u = clearParameter(t, forward: entry, within: range, on: edge) else { return nil }
        let (from, to) = (edge.from, edge.to)
        let t0 = from.timestamp.epochMilliseconds
        let t1 = to.timestamp.epochMilliseconds
        let time = t0 + Int64((Double(t1 - t0) * u).rounded())
        guard time > t0, time < t1 else { return nil }
        let c = ZoneGeometry.point(at: u, from: from.coordinate, to: to.coordinate)
        var p = entry ? to : from
        p.latitude = c.latitude
        p.longitude = c.longitude
        p.timestamp = Date(epochMilliseconds: time)
        p.event = nil
        p.synthetic = true
        p.breakBefore = entry
        p.keep = true
        return p
    }
}
