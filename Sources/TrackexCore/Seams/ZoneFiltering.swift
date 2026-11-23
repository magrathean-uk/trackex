/// State carried from one `ZoneFiltering.filter` call to the next, so that a crossing split
/// between two inputs gives the same output as one input. Persist it with the points it produced.
public struct ZoneFilterState: Sendable, Hashable {
    /// The last raw input point seen, inside or outside.
    public var previousRaw: Point?
    /// Whether `previousRaw` lay inside the union of the zones.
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
/// Output rules: no point inside the union of the zones; a synthetic point on the rim where the
/// track leaves the outside and another where it re-enters it, the re-entry one with
/// `breakBefore`; a raw edge between two outside points that crosses a zone becomes two rim points
/// with a break; `keep` on every point that, or whose raw edge to a neighbour, lies within
/// `Contract.keepMarginMetres` of a zone; a rim point never lies inside another circle.
/// For any split `a + b` of an input: `filter(a) + filter(b) + finish()` equals
/// `filter(a + b) + finish()` when the same state value is carried through.
public protocol ZoneFiltering: Sendable {
    func filter(_ points: [Point], zones: [ZoneCircle], state: inout ZoneFilterState) -> [Point]
    /// Releases the held point at the end of a stream (session end, stationary, end of an import route).
    func finish(zones: [ZoneCircle], state: inout ZoneFilterState) -> [Point]
}

extension ZoneFiltering {
    /// `filter` for a live stream that may repeat itself: a point not later, to the millisecond, than the last
    /// raw point the state saw (or than the point before it in `points`) is dropped first. After a relaunch on the
    /// same boot Core Location can replay the fix the saved state already holds; filtered again it would be
    /// released twice under the same timestamp.
    public func filterLater(_ points: [Point], zones: [ZoneCircle], state: inout ZoneFilterState) -> [Point] {
        var last = state.previousRaw?.timestamp.epochMilliseconds
        let later = points.filter { point in
            let time = point.timestamp.epochMilliseconds
            if let last, time <= last { return false }
            last = time
            return true
        }
        return filter(later, zones: zones, state: &state)
    }
}
