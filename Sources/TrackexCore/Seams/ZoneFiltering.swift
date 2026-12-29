/// State carried from one `ZoneFiltering.filter` call to the next, so that a crossing split
/// between two inputs gives the same output as one input. Persist it with the points it produced.
public struct ZoneFilterState: Sendable, Hashable {
    /// The last raw input point seen. When it lay inside a zone its position is that zone's centre, never the
    /// fix (#89): the state is persisted, and no interior fix may be. A fix outside that may lie inside one
    /// (`ZoneClearance`) is not kept at all.
    public var previousRaw: Point?
    /// Whether `previousRaw` lay inside the union of the zones, or a later fix was withheld; with `previousRaw`
    /// nil, a break is owed.
    public var previousRawInside: Bool
    /// The last outside point, held back until the raw edge to its successor is known, because
    /// that edge can set its `keep` flag. Released by the next call or by `finish`.
    public var held: Point?

    public init(previousRaw: Point? = nil, previousRawInside: Bool = false, held: Point? = nil) {
        self.previousRaw = previousRaw
        self.previousRawInside = previousRawInside
        self.held = held
    }
}

/// Applies excluded zones to a time-ordered point stream (interfaces 1 and 3).
///
/// Output rules: no point inside the union of the zones, and no measured point whose accuracy leaves that open
/// (`ZoneClearance`); a synthetic point on the rim where the track leaves the outside and another where it
/// re-enters it, the re-entry one with `breakBefore`, each outside every zone and timed strictly between the two
/// raw points of its edge, or left out with the break kept; a raw edge between two outside points that crosses a
/// zone becomes two rim points with a break; `keep` on every point that, or whose raw edge to a neighbour, lies
/// within `Contract.keepMarginMetres` of a zone. When a break is owed and no earlier position is kept, that raw edge
/// cannot be judged, so with any zone the next point emitted is `keep` too, unless it carries its own `breakBefore`.
/// For any split `a + b` of an input: `filter(a) + filter(b) + finish()` equals
/// `filter(a + b) + finish()` when the same state value is carried through.
public protocol ZoneFiltering: Sendable {
    func filter(_ points: [Point], zones: [ZoneCircle], state: inout ZoneFilterState) -> [Point]
    /// Releases the held point at the end of a stream (session end, stationary, end of an import route). A break
    /// owed with no position kept stays in the state.
    func finish(zones: [ZoneCircle], state: inout ZoneFilterState) -> [Point]
}

extension ZoneFilterState {
    /// Whether `point` is the raw fix this state saw last again (same millisecond and position): after a relaunch
    /// on the same boot Core Location can hand over that fix once more. Compared by identity, not by "not later",
    /// so distinct fixes stamped earlier after a clock rollback still count.
    public func isReplay(_ point: Point) -> Bool {
        guard let previousRaw else { return false }
        return previousRaw.isSameFix(as: point)
    }
}

extension Point {
    /// The same fix: equal epoch milliseconds and position.
    func isSameFix(as other: Point) -> Bool {
        timestamp.epochMilliseconds == other.timestamp.epochMilliseconds
            && latitude == other.latitude && longitude == other.longitude
    }
}

extension ZoneFiltering {
    /// `filter` for a live stream that may repeat itself: a point that is the raw fix the state saw last (or the
    /// point before it in `points`) again is dropped first (`ZoneFilterState.isReplay`); filtered again it would be
    /// released twice under the same timestamp.
    public func filterLater(_ points: [Point], zones: [ZoneCircle], state: inout ZoneFilterState) -> [Point] {
        var last = state.previousRaw
        let fresh = points.filter { point in
            if let last, last.isSameFix(as: point) { return false }
            last = point
            return true
        }
        return filter(fresh, zones: zones, state: &state)
    }
}
