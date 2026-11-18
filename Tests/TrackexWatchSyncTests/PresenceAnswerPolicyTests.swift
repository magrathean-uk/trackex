import Foundation
import Testing
@testable import TrackexWatchSync

private let t0 = Date(timeIntervalSince1970: 1_781_604_000)

private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

/// A policy under mechanism A, armed, with a heartbeat at t0 and the first launch recorded.
private func armedA(staleAfter: TimeInterval = 180) -> WatchTrackingPolicy {
    var policy = WatchTrackingPolicy(mode: .a, staleAfter: staleAfter)
    _ = policy.handle(.launched(bootID: "boot-1"), at: t0)
    _ = policy.handle(.heartbeat, at: t0)
    _ = policy.handle(.arm, at: t0)
    return policy
}

/// A: movement with the phone absent, then the presence ping's wait running out without an answer.
private func takeOver(_ policy: inout WatchTrackingPolicy, at seconds: TimeInterval) {
    _ = policy.handle(.moving, at: at(seconds))
    _ = policy.handle(.presenceTimeout, at: at(seconds + WatchTrackingPolicy.presenceWait))
}

private func idleB(staleAfter: TimeInterval = 180) -> WatchTrackingPolicy {
    var policy = WatchTrackingPolicy(mode: .b, staleAfter: staleAfter)
    _ = policy.handle(.launched(bootID: "boot-1"), at: t0)
    _ = policy.handle(.heartbeat, at: t0)
    return policy
}

/// Mechanism A after the branch reviews: the activity report is bounded, arming starts the heartbeat clock,
/// and the phone's answer decides whether it is near.
@Suite struct PresenceAnswerPolicyTests {
    /// Dormant with a stale heartbeat, movement at `seconds`: the ping that asks the phone.
    private func pinged(at seconds: TimeInterval) throws -> (WatchTrackingPolicy, UUID) {
        var policy = armedA()
        _ = policy.handle(.tick, at: at(seconds - 1))
        #expect(policy.handle(.moving, at: at(seconds)) == [.sendPresencePing])
        let ping = try #require(policy.activePing)
        #expect(ping.sentAt == at(seconds))
        return (policy, ping.id)
    }

    /// One walking report, then nothing but the 15 s tick for hours with no kept point: the watch returns to
    /// dormant once the stillness interval has passed and stays there whatever the old report says.
    @Test func anOldActivityReportCannotHoldFullTrackingOn() {
        var policy = armedA()
        let report = at(150)
        var states: [TimeInterval: WatchState] = [:]
        var seconds: TimeInterval = 150
        while seconds <= 6 * 3600 {
            if policy.countsActivity(reportedAt: report, at: at(seconds)) { _ = policy.handle(.moving, at: at(seconds)) }
            _ = policy.handle(.tick, at: at(seconds))
            states[seconds] = policy.state
            seconds += 15
        }
        #expect(states[225] == .full)
        // While full the report is not counted again, so the stillness rule runs from the last real movement.
        #expect(policy.lastMovement == at(210))
        #expect(states[795] == .full)
        #expect(states[810] == .dormant)
        #expect(states.filter { $0.key >= 810 }.allSatisfy { $0.value == .dormant })
        #expect(policy.stillSince == at(810))
    }

    @Test func anActivityReportCountsOnlyWhileDormantAndRecent() {
        var policy = armedA()
        #expect(policy.countsActivity(reportedAt: at(10), at: at(20)))
        #expect(!policy.countsActivity(reportedAt: nil, at: at(20)))
        #expect(!policy.countsActivity(reportedAt: at(10), at: at(10 + WatchTrackingPolicy.stillAfter + 1)))
        _ = policy.handle(.moving, at: at(20))
        // At most once a minute, so the state file is not written on every tick.
        #expect(!policy.countsActivity(reportedAt: at(10), at: at(50)))
        #expect(policy.countsActivity(reportedAt: at(10), at: at(80)))

        // GPS refuted a report from before the stillness rule ended tracking; a newer report counts.
        var still = armedA()
        takeOver(&still, at: 200)
        #expect(!still.countsActivity(reportedAt: at(225), at: at(240)))
        _ = still.handle(.tick, at: at(800))
        #expect(still.state == .dormant && still.stillSince == at(800))
        #expect(!still.countsActivity(reportedAt: at(790), at: at(805)))
        #expect(still.countsActivity(reportedAt: at(801), at: at(805)))

        #expect(!idleB().countsActivity(reportedAt: at(10), at: at(20)))
    }

    @Test func armingStartsTheHeartbeatClockBeforeFirstContact() {
        var policy = WatchTrackingPolicy(mode: .a, staleAfter: 180)
        _ = policy.handle(.launched(bootID: "boot-1"), at: t0)
        _ = policy.handle(.arm, at: at(10))
        #expect(!policy.isPhoneAbsent(at: at(190)))
        #expect(policy.handle(.tick, at: at(190)) == [])
        _ = policy.handle(.tick, at: at(191))
        #expect(policy.phoneAbsent)
        #expect(policy.handle(.moving, at: at(200)) == [.sendPresencePing])
        // The first heartbeat replaces the arming clock.
        _ = policy.handle(.heartbeat, at: at(205))
        #expect(!policy.phoneAbsent && !policy.isTakeoverPending)

        // B has no arming: before its first heartbeat the phone counts as present.
        var b = WatchTrackingPolicy(mode: .b, staleAfter: 180)
        _ = b.handle(.arm, at: at(10))
        #expect(!b.isPhoneAbsent(at: at(10_000)))
    }

    @Test func aNearAnswerKeepsTheWatchDormant() throws {
        var (policy, id) = try pinged(at: 190)
        #expect(policy.handle(.presenceAnswer(id: id, near: true), at: at(195)) == [])
        #expect(policy.state == .dormant && !policy.isTakeoverPending && !policy.phoneAbsent)
        #expect(policy.lastHeartbeat == at(195))
        #expect(policy.activePing == nil)
        #expect(policy.handle(.presenceTimeout, at: at(221)) == [])
        #expect(policy.state == .dormant)
    }

    @Test func aFarAnswerTakesOverAtOnceAndHeartbeatsDoNotEndIt() throws {
        var (policy, id) = try pinged(at: 190)
        #expect(policy.handle(.presenceAnswer(id: id, near: false), at: at(195)) == [])
        #expect(policy.state == .full && policy.farSince == at(195) && policy.phoneAbsent)
        // The context the phone publishes with its answer, and later ones, arrive over the same relay.
        #expect(policy.handle(.heartbeat, at: at(196)) == [])
        #expect(policy.handle(.heartbeat, at: at(400)) == [])
        #expect(policy.state == .full)
        // The stillness rule still ends it; the phone then still counts as far, so movement asks again.
        _ = policy.handle(.keptPoint, at: at(300))
        #expect(policy.handle(.tick, at: at(900)) == [.flush])
        #expect(policy.state == .dormant && policy.phoneAbsent)
        #expect(policy.handle(.moving, at: at(910)) == [.sendPresencePing])
        let again = try #require(policy.activePing).id
        #expect(policy.handle(.presenceAnswer(id: again, near: true), at: at(915)) == [])
        #expect(policy.farSince == nil && !policy.phoneAbsent && policy.state == .dormant)
    }

    @Test func aFarAnswerAfterTheHeartbeatSaidNearStillTakesOver() throws {
        // The phone's context can arrive before its answer: the ping is still matched.
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(.heartbeat, at: at(192))
        #expect(!policy.isTakeoverPending && policy.state == .dormant)
        _ = policy.handle(.presenceAnswer(id: id, near: false), at: at(194))
        #expect(policy.state == .full)

        // Long after the movement it only marks the phone far; the next movement asks again.
        var late = try pinged(at: 190)
        _ = late.0.handle(.stoppedMoving, at: at(200))
        _ = late.0.handle(.presenceAnswer(id: late.1, near: false), at: at(260))
        #expect(late.0.state == .dormant && late.0.farSince != nil)
        #expect(late.0.handle(.moving, at: at(270)) == [.sendPresencePing])
    }

    @Test func aLateNearAnswerAfterTheTakeoverReturnsToDormant() throws {
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(.presenceTimeout, at: at(220))
        #expect(policy.state == .full)
        #expect(policy.handle(.presenceAnswer(id: id, near: true), at: at(300)) == [.flush])
        #expect(policy.state == .dormant)
    }

    @Test func anAnswerToAnOldPingOrTooLateChangesNothing() throws {
        var (policy, first) = try pinged(at: 190)
        _ = policy.handle(.heartbeat, at: at(195))
        _ = policy.handle(.tick, at: at(380))
        #expect(policy.handle(.moving, at: at(385)) == [.sendPresencePing])
        let second = try #require(policy.activePing).id
        let before = policy
        #expect(!policy.acceptsAnswer(to: first, at: at(390)))
        _ = policy.handle(.presenceAnswer(id: first, near: false), at: at(390))
        #expect(policy == before)
        _ = policy.handle(.presenceAnswer(id: second, near: false), at: at(391))
        #expect(policy.state == .full)

        var late = try pinged(at: 190)
        _ = late.0.handle(.heartbeat, at: at(195))
        #expect(!late.0.acceptsAnswer(to: late.1, at: at(190 + WatchTrackingPolicy.answerWindow + 1)))
        _ = late.0.handle(.presenceAnswer(id: late.1, near: false), at: at(190 + WatchTrackingPolicy.answerWindow + 1))
        #expect(late.0.farSince == nil && late.0.state == .dormant && late.0.activePing != nil)

        // Under B nothing is matched.
        var b = idleB()
        _ = b.handle(.presenceAnswer(id: first, near: false), at: at(10))
        #expect(b.state == .idle && b.farSince == nil)
    }

    /// Dormant with a fresh heartbeat, a fix far from where the phone answered from asks again at once.
    @Test func movingAwayFromThePhoneAsksAgainEvenWithAFreshHeartbeat() throws {
        var policy = armedA()
        _ = policy.handle(.heartbeat, at: at(100))
        #expect(!policy.phoneAbsent)
        #expect(policy.handle(.movedFromPhone, at: at(120)) == [.sendPresencePing])
        #expect(policy.isTakeoverPending && policy.state == .dormant)
        #expect(policy.handle(.movedFromPhone, at: at(130)) == [])
        // No answer: the watch takes over, and heartbeats alone no longer end it.
        #expect(policy.handle(.presenceTimeout, at: at(150)) == [])
        #expect(policy.state == .full && policy.farSince == at(150))
        #expect(policy.handle(.heartbeat, at: at(160)) == [])
        #expect(policy.state == .full)
        let id = try #require(policy.activePing).id
        #expect(policy.handle(.presenceAnswer(id: id, near: true), at: at(170)) == [.flush])
        #expect(policy.state == .dormant && policy.farSince == nil)

        // A heartbeat while the ping waits counts as near; the answer can still say otherwise, and no other
        // ping goes out for this signal while that answer can still come.
        var heard = armedA()
        _ = heard.handle(.heartbeat, at: at(100))
        _ = heard.handle(.movedFromPhone, at: at(120))
        _ = heard.handle(.heartbeat, at: at(125))
        #expect(!heard.isTakeoverPending && heard.state == .dormant)
        #expect(heard.handle(.movedFromPhone, at: at(180)) == [])
        _ = heard.handle(.tick, at: at(120 + WatchTrackingPolicy.answerWindow))
        _ = heard.handle(.heartbeat, at: at(120 + WatchTrackingPolicy.answerWindow))
        #expect(heard.handle(.movedFromPhone, at: at(121 + WatchTrackingPolicy.answerWindow)) == [.sendPresencePing])

        // Only a dormant watch under A.
        var b = idleB()
        #expect(b.handle(.movedFromPhone, at: at(10)) == [])
        var full = armedA()
        takeOver(&full, at: 200)
        #expect(full.handle(.movedFromPhone, at: at(240)) == [])
    }

    @Test func stoppingOrRearmingForgetsTheVerdict() throws {
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(.presenceAnswer(id: id, near: false), at: at(195))
        _ = policy.handle(.stopPressed, at: at(200))
        #expect(policy.farSince == nil && policy.activePing == nil)
        _ = policy.handle(.arm, at: at(210))
        _ = policy.handle(.heartbeat, at: at(211))
        #expect(!policy.phoneAbsent && policy.armedAt == at(210))
    }
}
