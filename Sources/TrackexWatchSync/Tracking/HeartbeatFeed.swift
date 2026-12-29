import Foundation

/// Feeds a received phone context into `WatchTrackingPolicy` at the context's own `heartbeat_at`, never at
/// the time it arrived, so a stale context the watch receives at launch (WatchConnectivity hands over the
/// last one it holds) is never taken as a fresh heartbeat (M01-T03 review). Presence is then evaluated at
/// `now` with a tick.
public enum HeartbeatFeed {
    public struct Outcome: Equatable, Sendable {
        /// The heartbeat reached the policy; false for an older, repeated or already-stale-while-absent one.
        public var fed: Bool
        public var actions: [WatchTrackingPolicy.Action]
    }

    /// The heartbeat counts at `now` at the latest, but the policy keeps the stamp the phone sent: the same context
    /// handed over again after a relaunch would otherwise look new each time while its stamp is ahead of `now`.
    public static func apply(heartbeatAt: Date, to policy: inout WatchTrackingPolicy, now: Date) -> Outcome {
        // A phone clock ahead of the watch must not stretch presence into the future.
        let stamp = min(heartbeatAt, now)
        var actions: [WatchTrackingPolicy.Action] = []
        let fed = heartbeatAt != policy.lastHeartbeatSentAt && shouldFeed(stamp, policy: policy, now: now)
        if fed {
            actions += policy.handle(.heartbeat, at: stamp)
            policy.lastHeartbeatSentAt = heartbeatAt
        }
        actions += policy.handle(.tick, at: now)
        return Outcome(fed: fed, actions: actions)
    }

    /// The phone drops a context older than the last it sent by less than this as overtaken (`WatchConnectivityLink`);
    /// a larger step back is a clock correction, which goes out, so the watch takes it too.
    static let clockCorrection: TimeInterval = 60

    static func shouldFeed(_ stamp: Date, policy: WatchTrackingPolicy, now: Date) -> Bool {
        if let last = policy.lastHeartbeat, stamp <= last {
            // A heartbeat far behind the last one is a phone clock set back, and only counts while it is recent here:
            // an old context handed over late stays refused. Without this every heartbeat is refused until the phone
            // clock passes the last stamp.
            guard last.timeIntervalSince(stamp) >= clockCorrection, now.timeIntervalSince(stamp) <= clockCorrection else {
                return false
            }
        }
        // Already stale while the phone counts as absent: feeding it at its own time would mark the phone
        // present for an instant and stop tracking, then start it again at the tick. It changes nothing else.
        if policy.phoneAbsent, now.timeIntervalSince(stamp) > policy.staleAfter { return false }
        return true
    }
}
