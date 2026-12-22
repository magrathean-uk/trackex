import Foundation
import Testing
@testable import TrackexWatchSync

private let t0 = Date(timeIntervalSince1970: 1_781_604_000)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

@Suite struct HeartbeatFeedTests {
    private func policy(heardAt seconds: TimeInterval) -> WatchTrackingPolicy {
        var policy = WatchTrackingPolicy(staleAfter: 180)
        _ = policy.handle(.heartbeat, at: at(seconds))
        return policy
    }

    @Test func aRepeatedOrSlightlyOlderHeartbeatIsNotFedAgain() {
        var current = policy(heardAt: 1000)
        #expect(!HeartbeatFeed.apply(heartbeatAt: at(1000), to: &current, now: at(1005)).fed)
        #expect(!HeartbeatFeed.apply(heartbeatAt: at(970), to: &current, now: at(1005)).fed, "overtaken, not a correction")
        #expect(current.lastHeartbeat == at(1000))
    }

    /// The phone clock is set back an hour: its heartbeats carry earlier stamps than the last one heard, and the
    /// watch takes them as they arrive instead of refusing them until the phone clock catches up.
    @Test func aHeartbeatAfterThePhoneClockWasSetBackIsFed() {
        var current = policy(heardAt: 1000)
        let corrected = at(1000 - 3600)
        let outcome = HeartbeatFeed.apply(heartbeatAt: corrected, to: &current, now: corrected.addingTimeInterval(5))
        #expect(outcome.fed)
        #expect(current.lastHeartbeat == corrected)
    }

    @Test func anOldContextHandedOverLateStaysRefused() {
        var current = policy(heardAt: 1000)
        let outcome = HeartbeatFeed.apply(heartbeatAt: at(1000 - 3600), to: &current, now: at(1010))
        #expect(!outcome.fed)
        #expect(current.lastHeartbeat == at(1000))
    }
}
