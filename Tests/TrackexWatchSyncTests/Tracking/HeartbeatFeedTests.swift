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

    /// The watch took over at 220 s. A context stamped after that but handed over when it is already stale must not
    /// end the recording: the phone is as absent as before.
    @Test func aStaleContextFromAfterTheTakeoverKeepsTracking() {
        var current = policy(heardAt: 0)
        _ = current.handle(.arm, at: at(0))
        _ = current.handle(.moving, at: at(190))
        _ = current.handle(.presenceTimeout, at: at(220))
        #expect(current.state == .full)
        let outcome = HeartbeatFeed.apply(heartbeatAt: at(230), to: &current, now: at(230 + 181))
        #expect(outcome == HeartbeatFeed.Outcome(fed: false, actions: []))
        #expect(current.state == .full && current.phoneAbsent)
    }

    @Test func aHeartbeatFromAPhoneClockAheadCountsAsNow() {
        var current = policy(heardAt: 1000)
        #expect(HeartbeatFeed.apply(heartbeatAt: at(5000), to: &current, now: at(1010)).fed)
        #expect(current.lastHeartbeat == at(1010))
    }

    /// The phone clock is an hour ahead. The watch hears it once, takes over later and is relaunched, and
    /// WatchConnectivity hands over the same context again: it says nothing new and must not end the recording.
    @Test func aRepeatedContextFromAPhoneClockAheadKeepsTracking() throws {
        var current = WatchTrackingPolicy(staleAfter: 180)
        _ = current.handle(.launched(bootID: "boot-1"), at: at(0))
        _ = current.handle(.arm, at: at(0))
        #expect(HeartbeatFeed.apply(heartbeatAt: at(3600), to: &current, now: at(5)).fed)
        _ = current.handle(.moving, at: at(190))
        _ = current.handle(.presenceTimeout, at: at(220))
        #expect(current.state == .full)

        var restored = try JSONDecoder().decode(WatchTrackingPolicy.self, from: JSONEncoder().encode(current))
        _ = restored.handle(.launched(bootID: "boot-1"), at: at(260))
        let before = restored
        let outcome = HeartbeatFeed.apply(heartbeatAt: at(3600), to: &restored, now: at(261))
        #expect(outcome == HeartbeatFeed.Outcome(fed: false, actions: []))
        #expect(restored == before)
        // A new heartbeat from the same phone clock still ends the recording.
        #expect(HeartbeatFeed.apply(heartbeatAt: at(3860), to: &restored, now: at(262)) == .init(fed: true, actions: [.flush]))
        #expect(restored.state == .dormant && restored.lastHeartbeat == at(262))
    }

    /// The same context once the watch clock has passed its stamp: it is still the heartbeat of 1010 s.
    @Test func aRepeatedContextIsNotFedAfterItsFutureStampHasPassed() {
        var current = policy(heardAt: 1000)
        #expect(HeartbeatFeed.apply(heartbeatAt: at(5000), to: &current, now: at(1010)).fed)
        #expect(!HeartbeatFeed.apply(heartbeatAt: at(5000), to: &current, now: at(5010)).fed)
        #expect(current.lastHeartbeat == at(1010))
    }

    /// The phone clock was an hour ahead and is set right: its next heartbeat carries an earlier stamp than the last
    /// one, yet is newer than when that one was heard. It counts at its own time, also when it arrives late.
    @Test func aHeartbeatAfterAPhoneClockAheadWasSetRightIsFed() {
        var current = policy(heardAt: 1000)
        #expect(HeartbeatFeed.apply(heartbeatAt: at(4610), to: &current, now: at(1010)).fed)
        #expect(HeartbeatFeed.apply(heartbeatAt: at(1070), to: &current, now: at(1170)).fed)
        #expect(current.lastHeartbeat == at(1070))
    }
}
