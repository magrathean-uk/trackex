import Foundation
import TrackexCore
import TrackexWatchSync

/// The watch's copy of the phone's zones and settings. Feed it each received application context
/// body; it keeps the applied zones for `ZoneFilter` and the zone sleep, and reports the settings to
/// hand to `WatchTrackingPolicy`.
final class WatchZones: @unchecked Sendable {
    private let lock = NSLock()
    private var applier: WatchContextApplier

    init(filterState: ZoneFilterState = ZoneFilterState()) {
        applier = WatchContextApplier(state: filterState)
    }

    /// Save this with the points `admit` produced; pass it back to `init` after a relaunch.
    var filterState: ZoneFilterState { lock.withLock { applier.filterState } }

    var zones: ZoneSet { lock.withLock { applier.zones } }

    func receive(contextBody body: Data) -> WatchContextApplier.Applied? {
        lock.withLock { applier.apply(body: body) }
    }

    func admit(_ points: [Point]) -> [Point] { lock.withLock { applier.admit(points) } }

    /// End of a tracking stretch: releases the held outside point.
    func finish() -> [Point] { lock.withLock { applier.finish() } }
}
