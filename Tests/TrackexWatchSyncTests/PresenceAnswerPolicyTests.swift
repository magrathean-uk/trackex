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
        #expect(policy.handle(presenceAnswer(id, near: true), at: at(195)) == [])
        #expect(policy.state == .dormant && !policy.isTakeoverPending && !policy.phoneAbsent)
        #expect(policy.lastHeartbeat == at(195))
        #expect(policy.activePing == nil)
        #expect(policy.handle(.presenceTimeout, at: at(221)) == [])
        #expect(policy.state == .dormant)
    }

    /// The owner walks with the phone: every answer and heartbeat moves the anchor with them, and pings go
    /// out at most once a minute however fast they go.
    @Test func aNearAnswerFromATravellingPhoneMovesTheAnchor() throws {
        var policy = armedA()
        _ = policy.handle(.heartbeat, at: at(100))
        _ = policy.handle(.position(northFix(0)), at: at(100))
        #expect(policy.presenceAnchor == northFix(0))
        #expect(policy.handle(.position(northFix(200)), at: at(120)) == [.sendPresencePing])
        let first = try #require(policy.activePing).id
        let phone = PresenceAnswer(pingID: first, fix: northFix(190))
        _ = policy.handle(.presenceAnswer(phone, watch: northFix(200)), at: at(125))
        #expect(policy.state == .dormant && policy.presenceAnchor == northFix(190) && policy.lastHeartbeat == at(125))
        // Within 150 m plus the fix's accuracy of the new anchor: nothing to ask.
        #expect(policy.handle(.position(northFix(300)), at: at(150)) == [])
        // Far enough, but the last ping went out less than a minute ago.
        #expect(policy.handle(.position(northFix(400)), at: at(170)) == [])
        #expect(policy.handle(.position(northFix(420)), at: at(185)) == [.sendPresencePing])
        // A heartbeat anchors at the watch's position, which the app reports next.
        _ = policy.handle(.heartbeat, at: at(200))
        #expect(policy.presenceAnchor == nil && !policy.isTakeoverPending)
        _ = policy.handle(.position(northFix(450)), at: at(200))
        #expect(policy.presenceAnchor == northFix(450))

        // Ten minutes at 5 m/s with a fix every 10 s, each ping answered near from where the watch is.
        var walk = armedA()
        _ = walk.handle(.heartbeat, at: at(100))
        var pings: [TimeInterval] = []
        for step in 0...60 {
            let seconds = 100 + TimeInterval(step) * 10
            let here = northFix(Double(step) * 50)
            if walk.handle(.position(here), at: at(seconds)) == [.sendPresencePing] {
                pings.append(seconds)
                let id = try #require(walk.activePing).id
                _ = walk.handle(.presenceAnswer(PresenceAnswer(pingID: id, fix: here), watch: here), at: at(seconds + 5))
            }
        }
        #expect(walk.state == .dormant && !pings.isEmpty && pings.count <= 11)
        #expect(zip(pings, pings.dropFirst()).allSatisfy { $1 - $0 >= WatchTrackingPolicy.pingInterval })
    }

    @Test func aFarAnswerTakesOverAtOnce() throws {
        var (policy, id) = try pinged(at: 190)
        #expect(policy.handle(presenceAnswer(id, near: false), at: at(195)) == [])
        #expect(policy.state == .full && policy.elsewhereSince == at(195) && policy.phoneAbsent)
        #expect(policy.presenceAnchor == northFix(0))
    }

    /// Tracking after a far verdict is ordinary tracking: a heartbeat from after it ends it, so does stillness.
    @Test func trackingAfterAFarAnswerEndsOnAHeartbeatOrStillness() throws {
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(presenceAnswer(id, near: false), at: at(195))
        // The context the phone published with its answer was stamped before the answer arrived.
        #expect(policy.handle(.heartbeat, at: at(194)) == [])
        #expect(policy.state == .full)
        #expect(policy.handle(.heartbeat, at: at(260)) == [.flush])
        #expect(policy.state == .dormant && policy.elsewhereSince == nil && !policy.phoneAbsent)

        var still = try pinged(at: 190)
        _ = still.0.handle(presenceAnswer(still.1, near: false), at: at(195))
        _ = still.0.handle(.keptPoint, at: at(300))
        #expect(still.0.handle(.tick, at: at(900)) == [.flush])
        #expect(still.0.state == .dormant && still.0.elsewhereSince == nil)
        // The heartbeat is stale, so movement asks again.
        #expect(still.0.handle(.moving, at: at(910)) == [.sendPresencePing])
    }

    @Test func zoneSleepAfterATakeoverEndsOnAHeartbeat() throws {
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(presenceAnswer(id, near: false), at: at(195))
        _ = policy.handle(.enteredZone, at: at(200))
        #expect(policy.state == .zoneSleep)
        #expect(policy.handle(.heartbeat, at: at(400)) == [.flush])
        #expect(policy.state == .dormant && policy.elsewhereSince == nil)
    }

    @Test func aFarAnswerAfterTheHeartbeatSaidNearStillTakesOver() throws {
        // The phone's context can arrive before its answer: the ping is still matched.
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(.heartbeat, at: at(192))
        #expect(!policy.isTakeoverPending && policy.state == .dormant)
        _ = policy.handle(presenceAnswer(id, near: false), at: at(194))
        #expect(policy.state == .full)

        // Long after the movement it takes nothing over and leaves no mark; the next movement asks again.
        var late = try pinged(at: 190)
        _ = late.0.handle(.stoppedMoving, at: at(200))
        _ = late.0.handle(presenceAnswer(late.1, near: false), at: at(260))
        #expect(late.0.state == .dormant && late.0.elsewhereSince == nil)
        #expect(late.0.handle(.moving, at: at(270)) == [.sendPresencePing])
    }

    @Test func aLateNearAnswerAfterTheTakeoverReturnsToDormant() throws {
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(.presenceTimeout, at: at(220))
        #expect(policy.state == .full && policy.elsewhereSince == nil)
        #expect(policy.handle(presenceAnswer(id, near: true), at: at(300)) == [.flush])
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
        _ = policy.handle(presenceAnswer(first, near: false), at: at(390))
        #expect(policy == before)
        _ = policy.handle(presenceAnswer(second, near: false), at: at(391))
        #expect(policy.state == .full)

        var late = try pinged(at: 190)
        _ = late.0.handle(.heartbeat, at: at(195))
        #expect(!late.0.acceptsAnswer(to: late.1, at: at(190 + WatchTrackingPolicy.answerWindow + 1)))
        _ = late.0.handle(presenceAnswer(late.1, near: false), at: at(190 + WatchTrackingPolicy.answerWindow + 1))
        #expect(late.0.elsewhereSince == nil && late.0.state == .dormant && late.0.activePing != nil)

        // Under B nothing is matched.
        var b = idleB()
        _ = b.handle(presenceAnswer(first, near: false), at: at(10))
        #expect(b.state == .idle && b.elsewhereSince == nil)
    }

    /// Dormant with a fresh heartbeat, a fix far from the anchor asks again; no answer takes over, and the
    /// next heartbeat ends that tracking.
    @Test func aFixFarFromTheAnchorAsksEvenWithAFreshHeartbeat() throws {
        var policy = armedA()
        _ = policy.handle(.heartbeat, at: at(100))
        #expect(policy.handle(.position(northFix(200)), at: at(100)) == [])
        #expect(policy.presenceAnchor == northFix(200))
        // Not far enough once the fix's own accuracy counts, or not accurate enough to count.
        #expect(policy.handle(.position(northFix(400, accuracy: 60)), at: at(105)) == [])
        #expect(policy.handle(.position(northFix(1000, accuracy: 100)), at: at(106)) == [])
        #expect(policy.handle(.position(northFix(400)), at: at(120)) == [.sendPresencePing])
        #expect(policy.isTakeoverPending && policy.state == .dormant && !policy.phoneAbsent)
        #expect(policy.handle(.position(northFix(600)), at: at(130)) == [])
        // No answer in time: the watch takes over at once although the heartbeat is fresh.
        #expect(policy.handle(.presenceTimeout, at: at(150)) == [])
        #expect(policy.state == .full && policy.elsewhereSince == at(150) && policy.phoneAbsent)
        #expect(policy.handle(.tick, at: at(160)) == [])
        #expect(policy.state == .full)
        #expect(policy.handle(.heartbeat, at: at(170)) == [.flush])
        #expect(policy.state == .dormant)

        // A heartbeat while the ping waits counts as near.
        var heard = armedA()
        _ = heard.handle(.heartbeat, at: at(100))
        _ = heard.handle(.position(northFix(0)), at: at(100))
        _ = heard.handle(.position(northFix(400)), at: at(120))
        _ = heard.handle(.heartbeat, at: at(125))
        #expect(!heard.isTakeoverPending && heard.state == .dormant)
        #expect(heard.handle(.presenceTimeout, at: at(150)) == [] && heard.state == .dormant)

        // Only a dormant watch under A, and only with an anchor from a heartbeat.
        var b = idleB()
        #expect(b.handle(.position(northFix(0)), at: at(10)) == [] && b.presenceAnchor == nil)
        var never = WatchTrackingPolicy(mode: .a, staleAfter: 180)
        _ = never.handle(.arm, at: at(0))
        _ = never.handle(.position(northFix(0)), at: at(10))
        #expect(never.presenceAnchor == nil)
    }

    /// A state armed by the build without the arming clock: the clock starts when it is loaded.
    @Test func aLegacyArmedStateGetsAnArmingClockAtLaunch() throws {
        var armed = WatchTrackingPolicy(mode: .a, staleAfter: 180)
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

    @Test func stoppingOrRearmingForgetsTheVerdict() throws {
        var (policy, id) = try pinged(at: 190)
        _ = policy.handle(presenceAnswer(id, near: false), at: at(195))
        _ = policy.handle(.stopPressed, at: at(200))
        #expect(policy.elsewhereSince == nil && policy.activePing == nil && policy.presenceAnchor == nil)
        _ = policy.handle(.arm, at: at(210))
        _ = policy.handle(.heartbeat, at: at(211))
        #expect(!policy.phoneAbsent && policy.armedAt == at(210))
    }
}
