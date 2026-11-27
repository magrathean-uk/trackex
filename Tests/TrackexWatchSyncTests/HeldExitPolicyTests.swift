import Foundation
import Testing
@testable import TrackexWatchSync

private let t0 = Date(timeIntervalSince1970: 1_781_604_000)

private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

/// A synthetic fix `metres` north of an arbitrary origin at `time`.
private func fix(northMetres metres: Double, at time: Date) -> PresenceAnswer.Fix {
    var fix = northFix(metres)
    fix.timestamp = time
    return fix
}

/// A policy under mechanism A, armed with a heartbeat at t0 and inside a zone from 10 s.
private func armedA() -> WatchTrackingPolicy {
    var policy = WatchTrackingPolicy(staleAfter: 180)
    _ = policy.handle(.launched(bootID: "boot-1"), at: t0)
    _ = policy.handle(.heartbeat, at: t0)
    _ = policy.handle(.arm, at: t0)
    return policy
}

/// The outing a takeover at a held zone exit starts ends on the answer to its ping, matched by id.
@Suite struct HeldExitPolicyTests {
    /// Review of round 2: ping at 0 s, hold at 30 s, exit at 31 s, an ordinary heartbeat stamped 32 s, a near answer
    /// at 33 s. The near answer to the held exit's ping ends the outing.
    @Test func aNearAnswerEndsAHeldExitOutingAfterAHeartbeat() throws {
        var policy = armedA()
        _ = policy.handle(.enteredZone, at: at(10))
        _ = policy.handle(.tick, at: at(181))
        _ = policy.handle(.moving, at: at(190))
        let ping = try #require(policy.activePing)
        _ = policy.handle(.presenceTimeout, at: at(220))
        _ = policy.handle(.leftZone, at: at(221))
        #expect(policy.state == .full && policy.exitTakeoverPing == ping.id)
        _ = policy.handle(.heartbeat, at: at(222))
        #expect(policy.state == .full)
        #expect(policy.handle(presenceAnswer(ping.id, near: true), at: at(223)) == [.flush])
        #expect(policy.state == .dormant && !policy.phoneAbsent && policy.exitTakeoverPing == nil)
    }

    /// A heartbeat carries no ping id: while the held exit's ping can be answered, a heartbeat outside the reply
    /// window (it may be the phone waking for the ping far away) leaves the outing running. A far answer settles
    /// the ping, and the next heartbeat ends the outing as usual.
    @Test(arguments: [true, false])
    func aHeartbeatDoesNotEndAHeldExitOutingWhileItsPingCanBeAnswered(timeoutDelivered: Bool) throws {
        var policy = armedA()
        _ = policy.handle(.enteredZone, at: at(10))
        _ = policy.handle(.tick, at: at(181))
        _ = policy.handle(.moving, at: at(190))
        let ping = try #require(policy.activePing)
        if timeoutDelivered {
            _ = policy.handle(.presenceTimeout, at: at(220))
        }
        _ = policy.handle(.leftZone, at: at(250))
        #expect(policy.handle(.heartbeat, at: at(400)) == [])
        #expect(policy.state == .full && policy.phoneAbsent)
        _ = policy.handle(presenceAnswer(ping.id, near: false), at: at(410))
        #expect(policy.state == .full && policy.exitTakeoverPing == nil)
        #expect(policy.handle(.heartbeat, at: at(420)) == [.flush])
        #expect(policy.state == .dormant)
    }

    /// Review of round 3: the phone is elsewhere. Ping at 0 s, takeover outside at 31 s, a kept fix at 32 s, then a
    /// matched answer without a phone fix at 33 s (the fallback near). It proves nothing: the outing keeps running
    /// and the moving fix at 38 s is still recorded.
    @Test func aNearAnswerWithoutAPhoneFixDoesNotEndAnOuting() throws {
        var policy = armedA()
        _ = policy.handle(.tick, at: at(181))
        _ = policy.handle(.moving, at: at(190))
        let ping = try #require(policy.activePing)
        _ = policy.handle(.presenceTimeout, at: at(221))
        #expect(policy.state == .full)
        _ = policy.handle(.keptPoint, at: at(222))
        #expect(policy.handle(.presenceAnswer(pingID: ping.id, verdict: .near), at: at(223)) == [])
        #expect(policy.state == .full && policy.phoneAbsent)
        _ = policy.handle(.keptPoint, at: at(228))
        #expect(policy.state == .full && policy.locationDemand == .full)
    }

    /// #156: the same outing driven through the mapping the watch app uses (`PresenceAnswer.policyEvent`): an
    /// answer without a phone fix, or with a stale one, keeps recording; a matched answer whose current phone fix
    /// lies beside the watch's ends the outing.
    @Test(arguments: [false, true])
    func theAppsAnswerMappingKeepsAFallbackNearFromEndingAnOuting(staleFix: Bool) throws {
        var policy = armedA()
        _ = policy.handle(.tick, at: at(181))
        _ = policy.handle(.moving, at: at(190))
        let ping = try #require(policy.activePing)
        _ = policy.handle(.presenceTimeout, at: at(221))
        _ = policy.handle(.keptPoint, at: at(222))
        let watch = fix(northMetres: 0, at: at(222))
        let fallback = PresenceAnswer(pingID: ping.id, fix: staleFix ? fix(northMetres: 0, at: at(100)) : nil)
        let event = fallback.policyEvent(watch: watch, at: at(223))
        #expect(event == .presenceAnswer(pingID: ping.id, verdict: .near, proven: false))
        #expect(policy.handle(event, at: at(223)) == [])
        #expect(policy.state == .full && policy.phoneAbsent)
    }

    @Test func theAppsAnswerMappingEndsAnOutingOnAProvenNear() throws {
        var policy = armedA()
        _ = policy.handle(.tick, at: at(181))
        _ = policy.handle(.moving, at: at(190))
        let ping = try #require(policy.activePing)
        _ = policy.handle(.presenceTimeout, at: at(221))
        _ = policy.handle(.keptPoint, at: at(222))
        let answer = PresenceAnswer(pingID: ping.id, fix: fix(northMetres: 40, at: at(220)))
        let event = answer.policyEvent(watch: fix(northMetres: 0, at: at(222)), at: at(223))
        #expect(event == .presenceAnswer(pingID: ping.id, verdict: .near, proven: true))
        #expect(policy.handle(event, at: at(223)) == [.flush])
        #expect(policy.state == .dormant && !policy.phoneAbsent)
    }

    /// Review of round 3: ping at 0 s, hold at 30 s, exit at 60 s, a genuine heartbeat at 550 s and no answer. Once
    /// the ping's answer window is over, the next tick decides on that heartbeat (still fresh) and ends the outing.
    @Test func aFreshHeartbeatEndsAHeldExitOutingOnceItsAnswerWindowIsOver() throws {
        var policy = armedA()
        _ = policy.handle(.enteredZone, at: at(10))
        _ = policy.handle(.tick, at: at(181))
        _ = policy.handle(.moving, at: at(190))
        _ = policy.handle(.presenceTimeout, at: at(220))
        _ = policy.handle(.leftZone, at: at(250))
        _ = policy.handle(.keptPoint, at: at(700))
        #expect(policy.handle(.heartbeat, at: at(740)) == [])
        #expect(policy.state == .full)
        _ = policy.handle(.keptPoint, at: at(780))
        #expect(policy.handle(.tick, at: at(791)) == [.flush])
        #expect(policy.state == .dormant && !policy.phoneAbsent && policy.exitTakeoverPing == nil)
    }

}
