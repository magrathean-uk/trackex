import Foundation

/// Decides whether a mechanism A session should ask the phone for a fresh context.
public enum PresenceProbeDecision {
    public static func shouldProbe(policy: WatchTrackingPolicy, now: Date, inFlight: Bool, lastStarted: Date?) -> Bool {
        guard policy.mode == .a, !inFlight, let heartbeat = policy.lastHeartbeat else { return false }
        if let lastStarted, now.timeIntervalSince(lastStarted) <= 60 { return false }
        switch policy.state {
        case .dormant:
            return now.timeIntervalSince(heartbeat) > policy.staleAfter - 60
        case .full:
            return policy.phoneAbsent
        default:
            return false
        }
    }
}
