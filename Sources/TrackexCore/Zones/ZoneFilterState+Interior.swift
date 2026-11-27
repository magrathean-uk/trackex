import Foundation

extension ZoneFilterState {
    /// This state with no fix inside `zones`, for a sink to persist (#89). `ZoneFilter` already keeps interior
    /// fixes out of the state it returns; this covers a state saved before that, or one a zone added since now
    /// covers. A hidden held point is dropped and an interior `previousRaw` moves to the centre of the zone
    /// that holds it; either way `previousRawInside` is set, so the next point emitted starts a new segment.
    public func withoutInterior(zones: [ZoneCircle]) -> ZoneFilterState {
        let circles = ZoneSet(circles: zones).circles
        let centres = Set(circles.map(\.centre))
        var state = self
        if let held, ZoneFilter.anchor(for: held.coordinate, in: circles) != nil {
            state.held = nil
            state.previousRawInside = true
        }
        if var raw = previousRaw, let anchor = ZoneFilter.anchor(for: raw.coordinate, in: circles) {
            state.previousRawInside = true
            if !centres.contains(raw.coordinate) {
                raw.latitude = anchor.latitude
                raw.longitude = anchor.longitude
                state.previousRaw = raw
            }
        }
        return state
    }
}
