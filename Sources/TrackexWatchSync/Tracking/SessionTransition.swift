/// What every session line about tracking carries.
public enum SessionLines {
    /// The mechanism as `tools/pilot/report.py` spells it: the watch takes over by itself, the only one built.
    public static let mechanism = "A"
}

/// The session lines for one policy change, as `tools/pilot/report.py` reads them
/// (tools/pilot/README.md). An outing opens when tracking starts and closes once the phone is back and the
/// watch no longer tracks; a dormant session is each stretch in the `dormant` state.
public enum SessionTransition: Equatable, Sendable {
    case outingStart
    case trackingStart
    case dormantStart
    case dormantEnd(reason: String)
    case outingEnd

    /// The lines in the order they are written; `outingOpen` says whether an outing is already open.
    public static func between(
        _ before: WatchTrackingPolicy, _ after: WatchTrackingPolicy, reason: String, outingOpen: Bool
    ) -> [SessionTransition] {
        var lines: [SessionTransition] = []
        let starting = !before.isTracking && after.isTracking
        if starting, !outingOpen { lines.append(.outingStart) }
        if before.state == .dormant, after.state != .dormant {
            lines.append(.dormantEnd(reason: dormantEndReason(after.state, reason: reason)))
        }
        if starting { lines.append(.trackingStart) }
        if before.state != .dormant, after.state == .dormant { lines.append(.dormantStart) }
        if outingOpen || starting, !after.isOuting { lines.append(.outingEnd) }
        return lines
    }

    private static func dormantEndReason(_ next: WatchState, reason: String) -> String {
        switch next {
        case .full, .zoneSleep: "phone_absent"
        case .needsReArm: "watch_restart"
        case .stopped: "stopped"
        case .idle: "mode_change"
        case .dormant: reason
        }
    }
}

extension WatchTrackingPolicy {
    /// An outing lasts while the phone is absent or the watch is tracking.
    var isOuting: Bool { phoneAbsent || isTracking }
}

/// The demand as the diagnostics lines spell it.
extension WatchTrackingPolicy.LocationDemand {
    public var name: String {
        switch self {
        case .none: "none"
        case .dormant: "dormant"
        case .full: "full"
        case .sleeping: "sleeping"
        }
    }
}
