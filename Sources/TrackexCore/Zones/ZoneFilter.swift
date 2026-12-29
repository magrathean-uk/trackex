import Foundation

/// The `ZoneFiltering` implementation (interfaces 1 and 3 of docs/api/hub-v1.md).
///
/// Walks a time-ordered stream one raw edge at a time. Raw points inside the union of the zones, or whose
/// accuracy leaves that open (`ZoneClearance`), are dropped; a raw edge that enters, leaves or crosses the union
/// yields synthetic rim points (the re-entry one with `breakBefore`); `keep` is set on every point that, or whose
/// raw edge to a neighbour, lies within `Contract.keepMarginMetres` of a zone. The last outside point waits in
/// `ZoneFilterState.held` until its successor's raw edge is known. `finish` releases it and starts a fresh
/// stream: no raw edge is drawn from before a `finish` to after it, nor across a point with `breakBefore` or a
/// gap over `Contract.segmentGapSeconds`.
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
                if let h = state.held, !Self.isWithheld(h, circles) { out.append(h) }
                state = ZoneFilterState()
            }
            let verdict = ZoneClearance.verdict(p, circles: circles)
            let pointNear = circles.contains { Self.gap(of: p.coordinate, to: $0) <= Contract.keepMarginMetres }
            var candidate = p
            candidate.keep = p.keep || pointNear
            // A last raw point saved as outside that the current zones no longer clear (an older build's, or a zone
            // edit): when its position is outside them, it is not used as the start of an edge.
            if let raw = state.previousRaw, !state.previousRawInside,
               ZoneClearance.verdict(raw, circles: circles) == .uncertain {
                state = ZoneFilterState(previousRaw: nil, previousRawInside: true)
            }
            // A break owed with no position kept (`withoutInterior`, a withheld fix): the next point emitted carries it.
            if state.previousRaw == nil, state.previousRawInside, verdict == .clear {
                candidate.breakBefore = true
                // The raw edge from the withheld fix may pass within the keep margin, and nothing is left to judge
                // it by: keep this end of it. A point that itself starts a segment has no such edge.
                if !p.breakBefore, !circles.isEmpty { candidate.keep = true }
            }
            if let prev = state.previousRaw {
                let edge = Self.analyse(from: prev.coordinate, to: p.coordinate, circles: circles)
                // The zones may have changed since the previous call (an edit): the held point and the
                // inside flag were computed against the old ones, so judge the previous point again.
                let prevInside = state.previousRawInside || circles.contains { Self.gap(of: prev.coordinate, to: $0) < 0 }
                if var h = state.held, !Self.isWithheld(h, circles) {
                    h.keep = h.keep || edge.near
                    out.append(h)
                }
                let breakPending = Self.emitRims(
                    on: RimEdge(from: prev, to: p, circles: circles), intervals: edge.intervals, breakOwed: prevInside,
                    endHidden: verdict != .clear, into: &out)
                if verdict == .clear {
                    candidate.keep = candidate.keep || edge.near
                    if breakPending { candidate.breakBefore = true }
                }
            }
            state = Self.state(after: p, verdict: verdict, held: candidate, from: state, circles: circles)
        }
        return out
    }

    /// The state after raw point `p`: only a clear fix is kept as it is.
    private static func state(
        after p: Point, verdict: ZoneClearance.Verdict, held: Point, from state: ZoneFilterState, circles: [ZoneCircle]
    ) -> ZoneFilterState {
        switch verdict {
        case .clear:
            return ZoneFilterState(previousRaw: p, previousRawInside: false, held: held)
        case .inside:
            // An interior fix never enters the state, which sinks persist (#89): the next raw edge starts from
            // the centre of the zone that hid it, which is already stored with the zone, and carries the break.
            let raw = anchor(for: p.coordinate, in: circles).map { anchored(p, at: $0) }
            return ZoneFilterState(previousRaw: raw, previousRawInside: true)
        case .uncertain:
            // Nothing of an uncertain fix is kept, only the break. An anchor from a fix inside stays, so the
            // way out still gets its rim point.
            return ZoneFilterState(previousRaw: state.previousRawInside ? state.previousRaw : nil, previousRawInside: true)
        }
    }

    public func finish(zones: [ZoneCircle], state: inout ZoneFilterState) -> [Point] {
        // The zones may have changed since the point was held: judge it against the current ones.
        let circles = ZoneSet(circles: zones).circles
        let owed = ZoneFilterState(previousRaw: nil, previousRawInside: true)
        if let held = state.held, Self.isWithheld(held, circles) {
            state = owed
            return []
        }
        let released = state.held.map { [$0] } ?? []
        // A break owed with no position kept outlives the stream, or the next one would be joined across it.
        state = state.previousRaw == nil && state.previousRawInside ? owed : ZoneFilterState()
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

    private static func isWithheld(_ point: Point, _ circles: [ZoneCircle]) -> Bool {
        ZoneClearance.verdict(point, circles: circles) != .clear
    }

    /// Metres from the circle's rim to the point: negative inside.
    private static func gap(of c: Coordinate, to circle: ZoneCircle) -> Double {
        ZoneGeometry.distance(from: circle.centre, to: c) - circle.radiusMetres
    }
}
