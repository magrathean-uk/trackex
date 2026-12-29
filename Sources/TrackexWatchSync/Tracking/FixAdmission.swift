import Foundation
import TrackexCore

/// Whether a watch fix becomes a track point, and when its zone transition reaches the policy.
public enum FixAdmission {
    /// An exit that ends a held wait takes over at this very fix, so the policy hears of it before the point
    /// decision; any other transition reaches it after (a fix that enters a zone is never a point anyway). A wait
    /// that ran out at this fix's time but whose timer has not fired yet counts as held, or the exit fix would be
    /// decided against a dormant policy and dropped.
    static func appliesFirst(_ transition: ZoneSleepTracker.Transition?, policy: WatchTrackingPolicy, at now: Date) -> Bool {
        guard case .exit = transition else { return false }
        return policy.exitTakesOver(at: now)
    }

    /// A fix taken at full accuracy while the policy tracks, or the exit fix a held takeover started at: that one
    /// was taken under the dormant demand, so it needs a usable accuracy. Never a fix that enters a zone.
    static func admits(
        takenUnder: WatchTrackingPolicy.LocationDemand, exitTakeover: Bool, policy: WatchTrackingPolicy,
        transition: ZoneSleepTracker.Transition?, accuracy: Double
    ) -> Bool {
        if case .enter = transition { return false }
        guard policy.state == .full else { return false }
        if takenUnder == .full { return true }
        return exitTakeover && accuracy >= 0 && accuracy <= WatchTrackingPolicy.usableAccuracy
    }

    /// The admission of one fix, in the order `WatchTracker.received` runs it.
    public struct Decision: Equatable, Sendable {
        /// The fix is a point candidate: it goes on to `keep`.
        public let admitted: Bool
        /// The fix is the exit a held takeover started at, the outing's anchor.
        public let exitTakeover: Bool
        /// A transition still to reach the policy, after the point decision.
        public let later: ZoneSleepTracker.Transition?
    }

    /// The production order, shared with the tests: a held exit reaches the policy through `apply` first, so the
    /// policy (read again through `policy`) already tracks when the point decision runs; any other transition is
    /// returned in `later` for the caller to apply after its point work.
    public static func decide( // swiftlint:disable:this function_parameter_count
        _ transition: ZoneSleepTracker.Transition?, takenUnder: WatchTrackingPolicy.LocationDemand, accuracy: Double,
        policy: () -> WatchTrackingPolicy, at now: Date, apply: (ZoneSleepTracker.Transition) -> Void
    ) -> Decision {
        let exitFirst = appliesFirst(transition, policy: policy(), at: now)
        if exitFirst, let transition { apply(transition) }
        let exitTakeover = exitFirst && policy().state == .full
        let admitted = admits(
            takenUnder: takenUnder, exitTakeover: exitTakeover, policy: policy(), transition: transition, accuracy: accuracy)
        return Decision(admitted: admitted, exitTakeover: exitTakeover, later: exitFirst ? nil : transition)
    }

    /// How an admitted point is kept: the exit fix of a held takeover is the outing's anchor, kept even where
    /// spacing would drop it (its accuracy is already bounded by `admits`); any other point passes `PointSpacing`.
    /// A fix without a calendar date is never kept: the phone would refuse the whole batch that carried it.
    public static func keep(_ point: Point, exitTakeover: Bool, spacing: inout PointSpacing) -> PointSpacing.Keep? {
        guard point.hasDay else { return nil }
        return exitTakeover ? spacing.anchor(point) : spacing.keep(point, holdAfter: PointSpacing.watchHoldSeconds)
    }
}
