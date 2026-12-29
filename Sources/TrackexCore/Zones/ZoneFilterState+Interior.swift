import Foundation

extension ZoneFilterState {
    /// This state with no fix inside `zones`, or possibly inside one (`ZoneClearance`), for a sink to persist (#89).
    /// An uncertain position is removed outright, the break still owed. `ZoneFilter` already keeps such
    /// fixes out of the state it returns; this covers a state saved before that, or one a zone added since now
    /// covers. A hidden held point is dropped and an interior `previousRaw` becomes an anchor at the centre of the
    /// zone that holds it; either way `previousRawInside` is set, so the next point emitted starts a new segment.
    /// An anchor no current zone holds (its zone was removed, or it stood for a deleted area) loses its position
    /// but keeps the break it owes (`previousRaw` nil, `previousRawInside` set), so the removed zone's centre is
    /// not kept and the next point stored still starts a new segment.
    public func withoutInterior(zones: [ZoneCircle]) -> ZoneFilterState {
        let circles = ZoneSet(circles: zones).circles
        var state = self
        if let held, ZoneClearance.verdict(held, circles: circles) != .clear {
            state.held = nil
            state.previousRawInside = true
        }
        if let raw = previousRaw {
            if let anchor = ZoneFilter.anchor(for: raw.coordinate, in: circles) {
                state.previousRawInside = true
                state.previousRaw = ZoneFilter.anchored(raw, at: anchor)
            } else if previousRawInside, state.held == nil {
                state = ZoneFilterState(previousRaw: nil, previousRawInside: true)
            } else if ZoneClearance.verdict(raw, circles: circles) != .clear {
                state.previousRaw = nil
                state.previousRawInside = true
            }
        }
        return state
    }
}

extension ZoneFiltering {
    /// `finish` at the end of a tracking stretch that another may follow (round 2 review): the next point emitted
    /// carries `breakBefore`, so no reader joins two stretches, also one that filters across deliveries. The owed
    /// break is kept in the state (`previousRaw` nil, `previousRawInside` set), so it survives a restart.
    public func finishStretch(zones: [ZoneCircle], state: inout ZoneFilterState) -> [Point] {
        let released = finish(zones: zones, state: &state)
        state = ZoneFilterState(previousRaw: nil, previousRawInside: true)
        return released
    }

    /// `finish` at the end of one delivery that the stream continues past, such as one watch transfer (#212): the
    /// held point is released as `finish` would, but the last raw point stays in the state, so the raw edge to the
    /// next delivery's first point is still judged against the zones and a crossing there gets its rim points and
    /// break. A sampling gap or `breakBefore` at the next point starts a fresh stream as usual.
    public func finishDelivery(zones: [ZoneCircle], state: inout ZoneFilterState) -> [Point] {
        let last = state.previousRaw
        let lastInside = state.previousRawInside
        let released = finish(zones: zones, state: &state)
        state = ZoneFilterState(previousRaw: last, previousRawInside: lastInside)
        return released
    }
}
