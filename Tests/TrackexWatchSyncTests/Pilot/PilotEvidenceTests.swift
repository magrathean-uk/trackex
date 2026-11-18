import Foundation
import Testing
import TrackexCore
import TrackexWatchSync

private let start = Date(timeIntervalSince1970: 1_781_604_000)

private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

/// The session lines and the fix summary the pilot report reads, from the app's linked pilot sources.
@Suite struct PilotEvidenceTests {
    private func armedA() -> WatchTrackingPolicy {
        var policy = WatchTrackingPolicy(mode: .a, staleAfter: 180)
        _ = policy.handle(.launched(bootID: "boot-1"), at: start)
        _ = policy.handle(.heartbeat, at: start)
        return policy
    }

    @Test func aTakeoverOpensAnOutingAndTheHeartbeatClosesIt() {
        let idle = armedA()
        var dormant = idle
        _ = dormant.handle(.arm, at: at(1))
        #expect(SessionTransition.between(idle, dormant, reason: "arm", outingOpen: false) == [.dormantStart])

        var pending = dormant
        _ = pending.handle(.moving, at: at(200))
        #expect(SessionTransition.between(dormant, pending, reason: "policy", outingOpen: false).isEmpty)

        var full = pending
        _ = full.handle(.presenceTimeout, at: at(230))
        #expect(SessionTransition.between(pending, full, reason: "presence_timeout", outingOpen: false)
            == [.outingStart, .dormantEnd(reason: "phone_absent"), .trackingStart])

        var still = full
        _ = still.handle(.tick, at: at(830))
        #expect(still.state == .dormant)
        #expect(SessionTransition.between(full, still, reason: "policy", outingOpen: true) == [.dormantStart])

        var back = still
        _ = back.handle(.heartbeat, at: at(900))
        #expect(SessionTransition.between(still, back, reason: "heartbeat", outingOpen: true) == [.outingEnd])
    }

    @Test func anAnsweredPingIsNoOuting() {
        var dormant = armedA()
        _ = dormant.handle(.arm, at: at(1))
        _ = dormant.handle(.moving, at: at(200))
        var answered = dormant
        _ = answered.handle(.heartbeat, at: at(205))
        #expect(SessionTransition.between(dormant, answered, reason: "heartbeat", outingOpen: false).isEmpty)
    }

    /// `presence_end` outcomes, and which of them withdraw a ping WatchConnectivity has not delivered yet.
    @Test func aPingIsWithdrawnOnlyWhenNobodyNeedsItsAnswer() throws {
        var dormant = armedA()
        _ = dormant.handle(.arm, at: at(1))
        var pending = dormant
        _ = pending.handle(.moving, at: at(200))
        let id = try #require(pending.activePing).id
        #expect(PresenceOutcome.between(dormant, pending, reason: "policy") == nil)

        // No answer in time: the queued ping stays, so its late delivery brings the answer that ends tracking.
        var timedOut = pending
        _ = timedOut.handle(.presenceTimeout, at: at(230))
        let takeover = try #require(PresenceOutcome.between(pending, timedOut, reason: "presence_timeout"))
        #expect(takeover == .takeover && !takeover.withdrawsPing)

        var far = pending
        _ = far.handle(.presenceAnswer(id: id, near: false), at: at(205))
        #expect(PresenceOutcome.between(pending, far, reason: PresenceOutcome.farReason) == .phoneFar)

        var near = pending
        _ = near.handle(.presenceAnswer(id: id, near: true), at: at(205))
        #expect(PresenceOutcome.between(pending, near, reason: "phone_near") == .phoneNearby)

        // A heartbeat alone: the ping stays, because its answer still shows whether the phone is near.
        var heard = pending
        _ = heard.handle(.heartbeat, at: at(205))
        let nearby = try #require(PresenceOutcome.between(pending, heard, reason: "heartbeat"))
        #expect(nearby == .phoneNearby && !nearby.withdrawsPing)

        var still = pending
        _ = still.handle(.stoppedMoving, at: at(205))
        #expect(PresenceOutcome.between(pending, still, reason: "still")?.withdrawsPing == true)
        var stopped = pending
        _ = stopped.handle(.stopPressed, at: at(205))
        #expect(PresenceOutcome.between(pending, stopped, reason: "stopped") == .cancelled)
        #expect(PresenceOutcome.cancelled.withdrawsPing)
    }

    @Test func aPressUnderBOpensAndStoppingWithThePhoneBackClosesIt() {
        var idle = WatchTrackingPolicy(mode: .b, staleAfter: 180)
        _ = idle.handle(.heartbeat, at: start)
        var tracking = idle
        _ = tracking.handle(.startPressed, at: at(10))
        #expect(SessionTransition.between(idle, tracking, reason: "press", outingOpen: false)
            == [.outingStart, .trackingStart])
        var stopped = tracking
        _ = stopped.handle(.stopPressed, at: at(20))
        #expect(SessionTransition.between(tracking, stopped, reason: "stopped", outingOpen: true) == [.outingEnd])
    }

    @Test func aRestartEndsTheDormantSession() {
        var dormant = armedA()
        _ = dormant.handle(.arm, at: at(1))
        var restarted = dormant
        _ = restarted.handle(.launched(bootID: "boot-2"), at: at(10))
        #expect(SessionTransition.between(dormant, restarted, reason: "watch_restart", outingOpen: false)
            == [.dormantEnd(reason: "watch_restart")])
    }

    @Test func theFixSummaryCountsWithoutPositions() {
        var summary = FixSummary()
        #expect(summary.isEmpty && !summary.isDue(at: at(100)))
        typealias Sample = FixSummary.Sample
        let samples: [(Sample, TimeInterval)] = [
            (Sample(accuracy: 30, fromPhone: true, fullAccuracy: false, kept: false, insideZone: false), 0),
            (Sample(accuracy: 10, fromPhone: false, fullAccuracy: true, kept: true, insideZone: false), 20),
            (Sample(accuracy: -1, fromPhone: false, fullAccuracy: true, kept: false, insideZone: true), 40),
            (Sample(accuracy: 20, fromPhone: false, fullAccuracy: true, kept: false, insideZone: false), 50)
        ]
        for (sample, seconds) in samples { summary.add(sample, demand: "dormant", at: at(seconds)) }
        #expect(!summary.isDue(at: at(59)))
        #expect(summary.isDue(at: at(60)))
        let fields = summary.fields(at: at(60))
        #expect(fields["fixes"] == .int(4) && fields["kept"] == .int(1))
        #expect(fields["gps"] == .int(3) && fields["phone"] == .int(1))
        #expect(fields["full_accuracy"] == .int(3) && fields["full_in_zone"] == .int(1))
        #expect(fields["accuracy_median"] == .double(20) && fields["accuracy_best"] == .double(10))
        #expect(fields["demand"] == .string("dormant") && fields["window_s"] == .double(60))
        #expect(fields["lat"] == nil && fields["lon"] == nil)
    }
}
