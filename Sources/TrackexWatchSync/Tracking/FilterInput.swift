import TrackexCore

/// One input to `ZoneFilter`, kept in memory until the points it produces are in the queue.
public enum FilterInput: Equatable, Sendable {
    case points([Point])
    /// The end of a tracking stretch: the filter releases its held point.
    case finish
}

extension [FilterInput] {
    /// Runs the inputs in order through `filter`, starting from `state`, which ends as the state after the
    /// last input. Replaying inputs kept after a failed write from the saved state releases the same points
    /// they would have released one by one, because `filter(a) + filter(b)` equals `filter(a + b)` when the
    /// state is carried. The fix the state saw last, replayed after a relaunch, is dropped
    /// (`ZoneFilterState.isReplay`), so no fix is released twice. The state it ends with holds no position the
    /// zones withhold, also when no input reached the filter (a repeated fix after a zone edit).
    public func replay(through filter: any ZoneFiltering, zones: [ZoneCircle], state: inout ZoneFilterState) -> [Point] {
        var released: [Point] = []
        for input in self {
            switch input {
            case let .points(raw): released += filter.filterLater(raw, zones: zones, state: &state)
            case .finish: released += filter.finishStretch(zones: zones, state: &state)
            }
        }
        state = state.withoutInterior(zones: zones)
        return released
    }
}
