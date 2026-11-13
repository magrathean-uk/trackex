import Foundation
import TrackexCore

/// Watch side of the phone context: holds the zones the watch filters and sleeps by, and the
/// settings the policy needs. Contexts replace each other whole; one that does not decode is
/// ignored and the previous one stays in force.
public struct WatchContextApplier: Sendable {
    public struct Applied: Sendable, Hashable {
        public var zones: ZoneSet
        public var mode: WatchMode
        public var staleAfter: TimeInterval
        public var ack: WatchAck?
        public var zonesChanged: Bool
    }

    public private(set) var zones = ZoneSet(circles: [])
    public private(set) var configVersion = 0
    private let filter: any ZoneFiltering
    private var state: ZoneFilterState

    /// The filter state, to save with the points it produced and restore with `init(filter:state:)`.
    public var filterState: ZoneFilterState { state }

    public init(filter: any ZoneFiltering = ZoneFilter(), state: ZoneFilterState = ZoneFilterState()) {
        self.filter = filter
        self.state = state
    }

    /// Applies a received body. Returns nil when it is malformed.
    public mutating func apply(body: Data) -> Applied? {
        guard let context = try? WatchPayloadCodec.decodePhoneContext(body) else { return nil }
        return apply(context)
    }

    public mutating func apply(_ context: PhoneContext) -> Applied? {
        // Each context replaces the last; `configVersion` is not a gate because the phone may restart its counter.
        let set = ZoneSet(circles: context.zones)
        let changed = set != zones
        zones = set
        configVersion = context.configVersion
        return Applied(
            zones: set, mode: context.mode, staleAfter: TimeInterval(context.staleAfterSeconds), ack: context.ack,
            zonesChanged: changed)
    }

    /// Points that pass `ZoneFilter` before they are buffered; the filter state carries across calls.
    public mutating func admit(_ points: [Point]) -> [Point] {
        filter.filter(points, zones: zones.circles, state: &state)
    }

    /// End of a tracking stretch: releases the held point.
    public mutating func finish() -> [Point] {
        filter.finish(zones: zones.circles, state: &state)
    }
}
