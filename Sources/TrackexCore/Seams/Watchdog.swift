public enum WatchdogReason: String, Sendable, Hashable, CaseIterable {
    case locationOff
    case locationDowngraded
    case notRunningWhileMoving
}

public enum WatchdogAction: Sendable, Hashable {
    case rearmTracking
    case openLocationSettings
}

/// Phone-side stop detection and its single alert (interface 9). One notification per episode;
/// none for the watch, which shows its own re-arm notification; none during a still period.
public protocol Watchdog: Sendable {
    /// Checks authorisation on every launch and raises the off or downgraded alert once per episode.
    func appDidLaunch(authorization: LocationAuthorization) async
    /// Moves the leave-circle trigger to the last recorded position.
    func didRecord(_ point: Point) async
    /// Handles a notification tap and ends the episode.
    func handleTap(_ reason: WatchdogReason) async -> WatchdogAction
}
