import Foundation
import Testing
@testable import TrackexWatchSync

private let t0 = Date(timeIntervalSince1970: 1_781_604_000)

private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

/// A policy under mechanism A, armed, with a heartbeat at t0 and the first launch recorded.
private func armedA(staleAfter: TimeInterval = 180) -> WatchTrackingPolicy {
    var policy = WatchTrackingPolicy(staleAfter: staleAfter)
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

private func idlePolicy(staleAfter: TimeInterval = 180) -> WatchTrackingPolicy {
    var policy = WatchTrackingPolicy(staleAfter: staleAfter)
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

        #expect(!idlePolicy().countsActivity(reportedAt: at(10), at: at(20)))
    }

    @Test func armingStartsTheHeartbeatClockBeforeFirstContact() {
        var policy = WatchTrackingPolicy(staleAfter: 180)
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
    }

    /// A near answer is not a heartbeat: the phone counts as present for a minute from its arrival, then the
    /// next movement asks again.
    @Test func aNearAnswerThenSilencePingsAgainAfterAMinuteOfMovement() throws {
        var (policy, id) = try pinged(at: 190)
        #expect(policy.handle(presenceAnswer(id, near: true), at: at(195)) == [])
        #expect(policy.state == .dormant && !policy.isTakeoverPending && !policy.phoneAbsent)
        #expect(policy.lastHeartbeat == t0 && policy.answeredNearAt == at(195) && policy.activePing == nil)
        #expect(policy.handle(.presenceTimeout, at: at(221)) == [] && policy.state == .dormant)
        // Moving on, with no heartbeat: nothing is asked while the near answer holds.
        var pings: [TimeInterval] = []
        for seconds in stride(from: 200.0, through: 285, by: 5) {
            let actions = policy.handle(.moving, at: at(seconds))
            if actions == [.sendPresencePing] { pings.append(seconds) }
        }
        #expect(pings == [260])
        #expect(!policy.isPhoneAbsent(at: at(255)) && policy.isPhoneAbsent(at: at(256)))
        #expect(policy.state == .dormant && policy.isTakeoverPending)
        // Unanswered, the second ping takes over.
        #expect(policy.handle(.presenceTimeout, at: at(290)) == [])
        #expect(policy.state == .full && policy.elsewhereSince == at(290))
    }

    /// A real heartbeat makes the phone present for the whole staleness interval: no ping however the watch moves.
    @Test func aHeartbeatSuppressesPingsForTheStaleAfterInterval() {
        var policy = armedA()
        _ = policy.handle(.heartbeat, at: at(100))
        var pings: [TimeInterval] = []
        for seconds in stride(from: 100.0, through: 310, by: 10) {
            let actions = policy.handle(.moving, at: at(seconds))
            if actions == [.sendPresencePing] { pings.append(seconds) }
        }
        #expect(pings == [290])
        #expect(policy.state == .dormant && policy.isTakeoverPending)
    }

    /// The phone publishes a context whenever a ping wakes it. That heartbeat keeps the phone present for a
    /// minute only, so an owner who walks away from a phone that answered at the door is asked about again.
    @Test func aHeartbeatSentInReplyToAPingCountsForAMinuteOnly() throws {
        var (policy, _) = try pinged(at: 200)
        _ = policy.handle(.heartbeat, at: at(202))
        #expect(!policy.isTakeoverPending)
        #expect(!policy.isPhoneAbsent(at: at(250)))
        #expect(policy.isPhoneAbsent(at: at(263)))
        #expect(policy.handle(.moving, at: at(263)) == [.sendPresencePing])
        // A heartbeat the phone sends on its own keeps the full interval.
        _ = policy.handle(.heartbeat, at: at(400))
        #expect(!policy.isPhoneAbsent(at: at(400 + 170)))
    }

    /// A second ping that gets no reply must not turn the first reply into an ordinary heartbeat.
    @Test func aLaterPingDoesNotReviveAnExpiredReplyHeartbeat() throws {
        var (policy, _) = try pinged(at: 200)
        _ = policy.handle(.heartbeat, at: at(202))
        #expect(policy.handle(.moving, at: at(265)) == [.sendPresencePing])
        #expect(policy.heartbeatWasPingReply == true)
        // Still judged as a reply: absent again, not present for the whole stale-after interval.
        #expect(policy.isPhoneAbsent(at: at(330)))
    }

    /// The context that comes with a far answer must not end the takeover it caused.
    @Test func aReplyHeartbeatDoesNotEndAFarTakeover() throws {
        var (policy, id) = try pinged(at: 200)
        _ = policy.handle(presenceAnswer(id, near: false), at: at(202))
        #expect(policy.state == .full)
        _ = policy.handle(.heartbeat, at: at(203))
        #expect(policy.state == .full)
        _ = policy.handle(.heartbeat, at: at(400))
        #expect(policy.state == .dormant)
    }

    @Test func aFarAnswerTakesOverAtOnce() throws {
        var (policy, id) = try pinged(at: 190)
        #expect(policy.handle(presenceAnswer(id, near: false), at: at(195)) == [])
        #expect(policy.state == .full && policy.elsewhereSince == at(195) && policy.phoneAbsent)
    }

    @Test func noAnswerInTimeTakesOver() throws {
        var (policy, _) = try pinged(at: 190)
        #expect(policy.handle(.presenceTimeout, at: at(219)) == [] && policy.state == .dormant)
        #expect(policy.handle(.presenceTimeout, at: at(220)) == [])
        #expect(policy.state == .full && policy.elsewhereSince == at(220) && policy.phoneAbsent)
        #expect(!policy.isPhoneElsewhere(at: at(220)))
    }

    /// Tracking after a takeover is ordinary tracking: a heartbeat stamped after it ends it, so does stillness;
    /// one stamped before it does not.
    @Test func trackingAfterATakeoverEndsOnALaterHeartbeatOrStillness() throws {
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(presenceAnswer(id, near: false), at: at(195))
        // The context the phone published with its answer was stamped before the answer arrived.
        #expect(policy.handle(.heartbeat, at: at(194)) == [])
        #expect(policy.state == .full && policy.elsewhereSince == at(195) && policy.isPhoneElsewhere(at: at(200)))
        #expect(policy.handle(.heartbeat, at: at(260)) == [.flush])
        #expect(policy.state == .dormant && policy.elsewhereSince == nil && !policy.phoneAbsent)

        var still = try pinged(at: 190)
        _ = still.0.handle(.presenceTimeout, at: at(220))
        _ = still.0.handle(.keptPoint, at: at(300))
        #expect(still.0.handle(.tick, at: at(899)) == [])
        #expect(still.0.handle(.tick, at: at(900)) == [.flush])
        #expect(still.0.state == .dormant && still.0.elsewhereSince == nil)
        // The heartbeat is stale, so movement asks again.
        #expect(still.0.handle(.moving, at: at(910)) == [.sendPresencePing])
    }

    /// Nothing of a stretch outlives it: the takeover mark, its ping and a near answer are gone, so a late answer
    /// to the ping that led to it is no longer matched.
    @Test func noPresenceStateSurvivesTheStretch() throws {
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(.presenceTimeout, at: at(220))
        #expect(policy.state == .full && policy.activePing?.id == id)
        #expect(policy.handle(.heartbeat, at: at(240)) == [.flush])
        #expect(policy.state == .dormant && !policy.isTakeoverPending)
        #expect(policy.elsewhereSince == nil && policy.activePing == nil && policy.answeredNearAt == nil)
        #expect(!policy.acceptsAnswer(to: id, at: at(250)))
        let after = policy
        _ = policy.handle(presenceAnswer(id, near: false), at: at(250))
        #expect(policy == after)
    }

    /// While the watch tracks, a late far answer neither ends the stretch nor moves the takeover time.
    @Test func aLateFarAnswerDuringTheStretchChangesNothing() throws {
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(.presenceTimeout, at: at(220))
        #expect(policy.handle(presenceAnswer(id, near: false), at: at(230)) == [])
        #expect(policy.state == .full && policy.elsewhereSince == at(220) && policy.answeredNearAt == nil)
        #expect(policy.activePing == nil && policy.phoneAbsent)
    }

    /// Review of round 2: a late near answer to the ping the stretch still holds ends it; the phone then counts
    /// as present for the near answer's validity. An answer to another ping changes nothing.
    @Test func aLateNearAnswerToTheCurrentPingEndsTheStretch() throws {
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(.presenceTimeout, at: at(220))
        let before = policy
        #expect(policy.handle(presenceAnswer(UUID(), near: true), at: at(229)) == [])
        #expect(policy == before)
        #expect(policy.handle(presenceAnswer(id, near: true), at: at(230)) == [.flush])
        #expect(policy.state == .dormant && !policy.phoneAbsent && policy.elsewhereSince == nil)
        #expect(policy.answeredNearAt == at(230) && policy.activePing == nil)
        #expect(!policy.isPhoneAbsent(at: at(290)))
    }

    @Test func zoneSleepAfterATakeoverEndsOnAHeartbeat() throws {
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(presenceAnswer(id, near: false), at: at(195))
        _ = policy.handle(.enteredZone, at: at(200))
        #expect(policy.state == .zoneSleep)
        #expect(policy.handle(.heartbeat, at: at(400)) == [.flush])
        #expect(policy.state == .dormant && policy.elsewhereSince == nil)
    }

    @Test func aFarAnswerAfterAHeartbeatStillTakesOver() throws {
        // The phone's context can arrive before its answer: the ping is still matched.
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(.heartbeat, at: at(192))
        #expect(!policy.isTakeoverPending && policy.state == .dormant)
        _ = policy.handle(presenceAnswer(id, near: false), at: at(194))
        #expect(policy.state == .full && policy.elsewhereSince == at(194))

        // Once the watch is still it takes nothing over and leaves no mark; the next movement asks again.
        var late = try pinged(at: 190)
        _ = late.0.handle(.stoppedMoving, at: at(200))
        _ = late.0.handle(presenceAnswer(late.1, near: false), at: at(260))
        #expect(late.0.state == .dormant && late.0.elsewhereSince == nil)
        #expect(late.0.handle(.moving, at: at(270)) == [.sendPresencePing])
    }

    @Test func anAnswerToAnOldPingOrTooLateChangesNothing() throws {
        var (policy, first) = try pinged(at: 190)
        _ = policy.handle(.heartbeat, at: at(195))
        _ = policy.handle(.tick, at: at(380))
        #expect(policy.handle(.moving, at: at(385)) == [.sendPresencePing])
        let second = try #require(policy.activePing).id
        let before = policy
        #expect(!policy.acceptsAnswer(to: first, at: at(390)))
        _ = policy.handle(presenceAnswer(first, near: false), at: at(390))
        #expect(policy == before)
        _ = policy.handle(presenceAnswer(second, near: false), at: at(391))
        #expect(policy.state == .full)

        var late = try pinged(at: 190)
        _ = late.0.handle(.heartbeat, at: at(195))
        #expect(!late.0.acceptsAnswer(to: late.1, at: at(190 + WatchTrackingPolicy.answerWindow + 1)))
        _ = late.0.handle(presenceAnswer(late.1, near: false), at: at(190 + WatchTrackingPolicy.answerWindow + 1))
        #expect(late.0.elsewhereSince == nil && late.0.state == .dormant && late.0.activePing != nil)

        // An idle policy matches nothing.
        var b = idlePolicy()
        _ = b.handle(presenceAnswer(first, near: false), at: at(10))
        #expect(b.state == .idle && b.elsewhereSince == nil)
    }

    /// A state armed by the build without the arming clock: the clock starts when it is loaded.
    @Test func aLegacyArmedStateGetsAnArmingClockAtLaunch() throws {
        var armed = WatchTrackingPolicy(staleAfter: 180)
        _ = armed.handle(.launched(bootID: "boot-1"), at: t0)
        _ = armed.handle(.arm, at: t0)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(armed)) as? [String: Any])
        object.removeValue(forKey: "armedAt")
        var legacy = try JSONDecoder().decode(WatchTrackingPolicy.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(legacy.armedAt == nil && !legacy.isPhoneAbsent(at: at(10_000)))
        #expect(legacy.handle(.launched(bootID: "boot-1"), at: at(500)) == [])
        #expect(legacy.armedAt == at(500) && legacy.state == .dormant)
        _ = legacy.handle(.tick, at: at(681))
        #expect(legacy.phoneAbsent)
        #expect(legacy.handle(.moving, at: at(690)) == [.sendPresencePing])

        // A state that has heard the phone keeps its heartbeat clock.
        var heard = armedA()
        object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(heard)) as? [String: Any])
        object.removeValue(forKey: "armedAt")
        heard = try JSONDecoder().decode(WatchTrackingPolicy.self, from: JSONSerialization.data(withJSONObject: object))
        _ = heard.handle(.launched(bootID: "boot-1"), at: at(500))
        #expect(heard.armedAt == nil)
    }

    /// A state file from the build with the presence anchor: the anchor (a phone position) is dropped on decode
    /// and the rest of the state carries on.
    @Test func oldPersistedPresenceFieldsAreIgnoredOnDecode() throws {
        let (policy, _) = try pinged(at: 190)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(policy)) as? [String: Any])
        object["presenceAnchor"] = ["latitude": 10.0, "longitude": 20.0, "horizontalAccuracy": 5.0, "timestamp": 0.0]
        object.removeValue(forKey: "answeredNearAt")
        var restored = try JSONDecoder().decode(WatchTrackingPolicy.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(restored == policy)
        let saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(restored)) as? [String: Any])
        #expect(saved["presenceAnchor"] == nil)
        _ = restored.handle(.presenceTimeout, at: at(220))
        #expect(restored.state == .full)
    }

    @Test func stoppingOrRearmingForgetsTheVerdict() throws {
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(presenceAnswer(id, near: false), at: at(195))
        _ = policy.handle(.stopPressed, at: at(200))
        #expect(policy.elsewhereSince == nil && policy.activePing == nil && policy.answeredNearAt == nil)
        _ = policy.handle(.arm, at: at(210))
        _ = policy.handle(.heartbeat, at: at(211))
        #expect(!policy.phoneAbsent && policy.armedAt == at(210))
    }
}

extension PresenceAnswerPolicyTests {
    /// Without a still report only the age of the movement holds a far answer back: it takes over up to
    /// `movementWindow` after the movement and not a second later.
    @Test(arguments: [(310, true), (311, false)] as [(TimeInterval, Bool)])
    func aFarAnswerTakesOverOnlyWhileTheMovementIsRecent(answeredAt: TimeInterval, takesOver: Bool) throws {
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(.heartbeat, at: at(192))
        #expect(policy.acceptsAnswer(to: id, at: at(answeredAt)))
        #expect(policy.handle(presenceAnswer(id, near: false), at: at(answeredAt)) == [])
        #expect(policy.state == (takesOver ? .full : .dormant))
        #expect(policy.elsewhereSince == (takesOver ? at(answeredAt) : nil))
        #expect(policy.lastMovement == at(190) && policy.activePing == nil)
    }

    /// Motion that alternates between still and walking: with no wait and no answer in the way, only the interval
    /// holds back the next ping.
    @Test func pingsGoOutAtMostOnceAMinute() {
        var policy = armedA()
        #expect(policy.handle(.moving, at: at(190)) == [.sendPresencePing])
        _ = policy.handle(.stoppedMoving, at: at(200))
        #expect(policy.handle(.moving, at: at(220)) == [])
        #expect(!policy.isTakeoverPending && policy.phoneAbsent)
        #expect(policy.handle(.moving, at: at(250)) == [.sendPresencePing])
    }

    /// A watch clock moved back after the ping makes its age negative; a step beyond the slack matches nothing.
    @Test func anAnswerAfterTheClockWasSetFarBackIsNotMatched() throws {
        let (policy, id) = try pinged(at: 190)
        #expect(policy.acceptsAnswer(to: id, at: at(200)))
        #expect(policy.acceptsAnswer(to: id, at: at(190 - WatchTrackingPolicy.clockSlack)), "a small step back is slack")
        #expect(!policy.acceptsAnswer(to: id, at: at(190 - WatchTrackingPolicy.clockSlack - 1)))
        #expect(!policy.acceptsAnswer(to: id, at: at(190 - 3600)))
    }
}
