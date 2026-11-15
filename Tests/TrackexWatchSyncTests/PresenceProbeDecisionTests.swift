import Foundation
import Testing
@testable import TrackexWatchSync

@Suite struct PresenceProbeDecisionTests {
    @Test func eligibilityAndRateLimit() {
        let start = Date(timeIntervalSince1970: 1000)
        var policy = WatchTrackingPolicy(mode: .a, staleAfter: 300)
        _ = policy.handle(.heartbeat, at: start)
        #expect(!PresenceProbeDecision.shouldProbe(policy: policy, now: start.addingTimeInterval(241), inFlight: false, lastStarted: nil))
        _ = policy.handle(.arm, at: start)
        #expect(!PresenceProbeDecision.shouldProbe(policy: policy, now: start.addingTimeInterval(240), inFlight: false, lastStarted: nil))
        #expect(PresenceProbeDecision.shouldProbe(policy: policy, now: start.addingTimeInterval(241), inFlight: false, lastStarted: nil))
        #expect(!PresenceProbeDecision.shouldProbe(policy: policy, now: start.addingTimeInterval(241), inFlight: true, lastStarted: nil))
        #expect(!PresenceProbeDecision.shouldProbe(
            policy: policy, now: start.addingTimeInterval(301), inFlight: false, lastStarted: start.addingTimeInterval(241)))
        #expect(PresenceProbeDecision.shouldProbe(
            policy: policy, now: start.addingTimeInterval(302), inFlight: false, lastStarted: start.addingTimeInterval(241)))
        _ = policy.handle(.moving, at: start.addingTimeInterval(301))
        #expect(policy.state == .full)
        #expect(PresenceProbeDecision.shouldProbe(policy: policy, now: start.addingTimeInterval(302), inFlight: false, lastStarted: nil))
        #expect(policy.handle(.heartbeat, at: start.addingTimeInterval(302)) == [.flush])
        #expect(policy.state == .dormant)
        _ = policy.handle(.configure(mode: .b, staleAfter: 300), at: start.addingTimeInterval(302))
        #expect(!PresenceProbeDecision.shouldProbe(policy: policy, now: start.addingTimeInterval(700), inFlight: false, lastStarted: nil))
    }
}
