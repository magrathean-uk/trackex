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

@Suite struct WatchTrackingPolicyTests {
    @Test func startsIdleWithoutALocationSession() {
        let policy = WatchTrackingPolicy(mode: .a, staleAfter: 180)
        #expect(policy.state == .idle)
        #expect(policy.locationDemand == .none)
        #expect(!policy.isPhoneAbsent(at: at(10_000)))
    }

    @Test func mechanismAStaleHeartbeatSwitchesToFull() {
        var policy = armedA()
        #expect(policy.state == .dormant)
        #expect(policy.locationDemand == .dormant)
        #expect(policy.handle(.tick, at: at(180)) == [])
        #expect(policy.state == .dormant)
        #expect(policy.handle(.tick, at: at(181)) == [])
        #expect(policy.state == .dormant)
        takeOver(&policy, at: 182)
        #expect(policy.state == .full)
        #expect(policy.locationDemand == .full)
    }

    @Test func mechanismAHeartbeatReturnStopsAndFlushes() {
        var policy = armedA()
        takeOver(&policy, at: 300)
        #expect(policy.handle(.heartbeat, at: at(600)) == [.flush])
        #expect(policy.state == .dormant)
        #expect(policy.handle(.heartbeat, at: at(610)) == [])
    }

    @Test func stalenessThresholdIsConfigurable() {
        var short = armedA(staleAfter: 60)
        takeOver(&short, at: 61)
        #expect(short.state == .full)

        var reconfigured = armedA(staleAfter: 60)
        _ = reconfigured.handle(.configure(mode: .a, staleAfter: 600), at: at(30))
        _ = reconfigured.handle(.tick, at: at(300))
        #expect(reconfigured.state == .dormant)
        takeOver(&reconfigured, at: 601)
        #expect(reconfigured.state == .full)
    }

    @Test func enteringAndLeavingAZoneSleepsAndWakesTheGPS() {
        var policy = armedA()
        takeOver(&policy, at: 200)
        #expect(policy.handle(.enteredZone, at: at(240)) == [])
        #expect(policy.state == .zoneSleep)
        #expect(policy.locationDemand == .sleeping)
        #expect(policy.handle(.leftZone, at: at(250)) == [])
        #expect(policy.state == .full)

        // Inside a zone when the phone goes missing: straight to zone sleep; heartbeat return flushes.
        var inside = armedA()
        _ = inside.handle(.enteredZone, at: at(10))
        #expect(inside.state == .dormant)
        takeOver(&inside, at: 200)
        #expect(inside.state == .zoneSleep)
        #expect(inside.handle(.heartbeat, at: at(300)) == [.flush])
        #expect(inside.state == .dormant)
        _ = inside.handle(.leftZone, at: at(310))
        #expect(inside.state == .dormant)
    }

    @Test func restartUnderAEntersNeedsReArmWithOneAlertPerEpisode() {
        var policy = armedA()
        _ = policy.handle(.tick, at: at(200))
        #expect(policy.handle(.launched(bootID: "boot-2"), at: at(300)) == [.postReArmNotification])
        #expect(policy.state == .needsReArm)
        #expect(policy.locationDemand == .none)
        // A second launch in the same boot, and a further restart before the tap, stay silent.
        #expect(policy.handle(.launched(bootID: "boot-2"), at: at(310)) == [])
        #expect(policy.handle(.launched(bootID: "boot-3"), at: at(320)) == [])
        #expect(policy.handle(.heartbeat, at: at(330)) == [])
        #expect(policy.handle(.tick, at: at(900)) == [])
        #expect(policy.state == .needsReArm)
    }

    @Test func reArmTapReturnsToDormantAndEndsTheEpisode() {
        var policy = armedA()
        _ = policy.handle(.launched(bootID: "boot-2"), at: at(10))
        _ = policy.handle(.heartbeat, at: at(20))
        #expect(policy.handle(.reArmTapped, at: at(30)) == [])
        #expect(policy.state == .dormant)
        #expect(policy.handle(.reArmTapped, at: at(40)) == [])
        #expect(policy.handle(.launched(bootID: "boot-3"), at: at(50)) == [.postReArmNotification])

        // Tapped while the phone is away: wait for movement.
        var away = armedA()
        _ = away.handle(.launched(bootID: "boot-2"), at: at(10))
        _ = away.handle(.tick, at: at(500))
        _ = away.handle(.reArmTapped, at: at(510))
        #expect(away.state == .dormant)
    }

    @Test func restartWhileNotArmedPostsNothing() {
        var policy = WatchTrackingPolicy(mode: .a, staleAfter: 180)
        #expect(policy.handle(.launched(bootID: "boot-1"), at: t0) == [])
        #expect(policy.handle(.launched(bootID: "boot-2"), at: at(10)) == [])
        #expect(policy.state == .idle)
        _ = policy.handle(.arm, at: at(20))
        _ = policy.handle(.stopPressed, at: at(30))
        #expect(policy.handle(.launched(bootID: "boot-3"), at: at(40)) == [])
        #expect(policy.state == .stopped)
    }

    @Test func restartUnderBPostsNoAlert() {
        var policy = idleB()
        _ = policy.handle(.startPressed, at: at(10))
        #expect(policy.handle(.launched(bootID: "boot-2"), at: at(20)) == [])
        #expect(policy.state == .idle)
        #expect(policy.handle(.launched(bootID: "boot-3"), at: at(30)) == [])
        #expect(policy.handle(.reArmTapped, at: at(40)) == [])
        #expect(policy.state == .idle)
    }

    @Test func mechanismBStartsInOnePress() {
        var policy = idleB()
        #expect(policy.locationDemand == .none)
        #expect(policy.handle(.startPressed, at: at(10)) == [])
        #expect(policy.state == .full)
        #expect(policy.handle(.startPressed, at: at(20)) == [])
        #expect(policy.state == .full)
    }

    @Test func mechanismBNudgesOncePerAbsenceAndNeverWhileFresh() {
        var policy = idleB()
        #expect(policy.handle(.tick, at: at(180)) == [])
        #expect(policy.handle(.tick, at: at(181)) == [.nudge])
        #expect(policy.state == .idle)
        #expect(policy.handle(.tick, at: at(400)) == [])
        #expect(policy.handle(.heartbeat, at: at(500)) == [])
        #expect(policy.handle(.tick, at: at(681)) == [.nudge])

        var tracking = idleB()
        _ = tracking.handle(.startPressed, at: at(10))
        #expect(tracking.handle(.tick, at: at(400)) == [])
    }

    @Test func mechanismBStopsByItselfWhenTheHeartbeatReturns() {
        var policy = idleB()
        _ = policy.handle(.tick, at: at(200))
        _ = policy.handle(.startPressed, at: at(210))
        _ = policy.handle(.enteredZone, at: at(220))
        #expect(policy.state == .zoneSleep)
        #expect(policy.handle(.heartbeat, at: at(300)) == [.flush])
        #expect(policy.state == .idle)
        #expect(policy.locationDemand == .none)
    }

    @Test func mechanismBNeverArmsADormantSession() {
        var policy = idleB()
        #expect(policy.handle(.arm, at: at(10)) == [])
        #expect(policy.state == .idle)
    }

    @Test func stopPressedFlushesAndStops() {
        var policy = idleB()
        _ = policy.handle(.startPressed, at: at(10))
        #expect(policy.handle(.stopPressed, at: at(20)) == [.flush])
        #expect(policy.state == .stopped)
        #expect(policy.handle(.stopPressed, at: at(30)) == [])
        #expect(policy.handle(.tick, at: at(500)) == [.nudge])
    }

    @Test func switchingToBDropsTheDormantSessionAndTheEpisode() {
        var policy = armedA()
        _ = policy.handle(.configure(mode: .b, staleAfter: 180), at: at(10))
        #expect(policy.state == .idle)

        var episode = armedA()
        _ = episode.handle(.launched(bootID: "boot-2"), at: at(10))
        _ = episode.handle(.configure(mode: .b, staleAfter: 180), at: at(20))
        #expect(episode.state == .idle)
    }

    @Test func leavingAZoneAfterALongSleepResumesFullTracking() {
        var policy = armedA()
        takeOver(&policy, at: 200)
        _ = policy.handle(.enteredZone, at: at(240))
        #expect(policy.state == .zoneSleep)
        #expect(policy.handle(.leftZone, at: at(2000)) == [])
        #expect(policy.state == .full)
    }

    @Test func movementSignalsDoNothingInB() {
        var policy = idleB()
        _ = policy.handle(.moving, at: at(10))
        _ = policy.handle(.keptPoint, at: at(20))
        #expect(policy.lastMovement == nil)
    }

    @Test func stillnessFlushesAndMovementResumes() {
        var policy = armedA()
        takeOver(&policy, at: 200)
        _ = policy.handle(.keptPoint, at: at(300))
        #expect(policy.handle(.tick, at: at(899)) == [])
        #expect(policy.state == .full)
        #expect(policy.handle(.tick, at: at(900)) == [.flush])
        #expect(policy.state == .dormant)
        takeOver(&policy, at: 901)
        #expect(policy.state == .full)
    }
}

/// Mechanism A's presence ping: movement with a stale heartbeat asks the phone before taking over.
@Suite struct PresencePingPolicyTests {
    @Test func movementWithAStaleHeartbeatAsksThePhoneOnceBeforeTakingOver() {
        var policy = armedA()
        _ = policy.handle(.tick, at: at(181))
        #expect(policy.phoneAbsent)
        #expect(policy.handle(.moving, at: at(190)) == [.sendPresencePing])
        #expect(policy.state == .dormant)
        #expect(policy.pendingTakeoverSince == at(190))
        // No second ping while one is pending, however often movement or ticks arrive.
        #expect(policy.handle(.moving, at: at(200)) == [])
        #expect(policy.handle(.tick, at: at(205)) == [])
        #expect(policy.handle(.moving, at: at(215)) == [])
        #expect(policy.state == .dormant)
        #expect(policy.isTakeoverPending)
    }

    @Test func aPhoneAnswerInTimeKeepsTheWatchDormant() {
        var policy = armedA()
        _ = policy.handle(.tick, at: at(181))
        _ = policy.handle(.moving, at: at(190))
        #expect(policy.handle(.heartbeat, at: at(195)) == [])
        #expect(!policy.phoneAbsent && !policy.isTakeoverPending)
        #expect(policy.handle(.presenceTimeout, at: at(220)) == [])
        #expect(policy.handle(.moving, at: at(225)) == [])
        #expect(policy.state == .dormant)
    }

    @Test func noAnswerTakesOverWhenTheWaitRunsOut() {
        var policy = armedA()
        _ = policy.handle(.tick, at: at(181))
        _ = policy.handle(.moving, at: at(190))
        #expect(policy.handle(.presenceTimeout, at: at(219)) == [])
        #expect(policy.state == .dormant)
        #expect(policy.handle(.presenceTimeout, at: at(220)) == [])
        #expect(policy.state == .full)
        #expect(!policy.isTakeoverPending)

        // A tick also ends the wait, in case the timer did not fire.
        var ticked = armedA()
        _ = ticked.handle(.moving, at: at(190))
        _ = ticked.handle(.tick, at: at(225))
        #expect(ticked.state == .full)
    }

    @Test func anAnswerAfterTheTakeoverReturnsToDormantThroughTheHeartbeat() {
        var policy = armedA()
        _ = policy.handle(.moving, at: at(190))
        _ = policy.handle(.presenceTimeout, at: at(220))
        #expect(policy.state == .full)
        #expect(policy.handle(.heartbeat, at: at(230)) == [.flush])
        #expect(policy.state == .dormant)
        #expect(!policy.isTakeoverPending)
    }

    @Test func movementStoppingWhilePendingCancelsTheTakeover() {
        var policy = armedA()
        _ = policy.handle(.moving, at: at(190))
        #expect(policy.isTakeoverPending)
        #expect(policy.handle(.stoppedMoving, at: at(200)) == [])
        #expect(!policy.isTakeoverPending && policy.lastMovement == nil)
        #expect(policy.handle(.presenceTimeout, at: at(220)) == [])
        #expect(policy.state == .dormant)
        // Moving again asks again.
        #expect(policy.handle(.moving, at: at(300)) == [.sendPresencePing])

        // A stale movement signal at the end of the wait does not take over either.
        var late = armedA()
        _ = late.handle(.moving, at: at(190))
        _ = late.handle(.presenceTimeout, at: at(190 + WatchTrackingPolicy.movementWindow + 1))
        #expect(late.state == .dormant && !late.isTakeoverPending)
    }

    @Test func stillnessDoesNotEndFullTracking() {
        var policy = armedA()
        takeOver(&policy, at: 190)
        #expect(policy.handle(.stoppedMoving, at: at(230)) == [])
        #expect(policy.state == .full)
    }

    @Test func rearmingOrSwitchingToBDropsAPendingTakeover() {
        var policy = armedA()
        _ = policy.handle(.moving, at: at(190))
        _ = policy.handle(.configure(mode: .b, staleAfter: 180), at: at(195))
        #expect(!policy.isTakeoverPending && policy.state == .idle)

        var stopped = armedA()
        _ = stopped.handle(.moving, at: at(190))
        _ = stopped.handle(.stopPressed, at: at(195))
        #expect(!stopped.isTakeoverPending)
        _ = stopped.handle(.presenceTimeout, at: at(230))
        #expect(stopped.state == .stopped)
    }

    @Test func pendingTakeoverSurvivesPersistence() throws {
        var policy = armedA()
        _ = policy.handle(.moving, at: at(190))
        var restored = try JSONDecoder().decode(WatchTrackingPolicy.self, from: JSONEncoder().encode(policy))
        #expect(restored.pendingTakeoverSince == at(190))
        _ = restored.handle(.tick, at: at(225))
        #expect(restored.state == .full)
    }

    @Test func oldPolicyDecodesWithoutMotion() throws {
        var current = armedA()
        _ = current.handle(.moving, at: at(10))
        #expect(current.lastMovement != nil)
        let data = try JSONEncoder().encode(current)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let added = ["lastMovement", "activePing", "elsewhereSince", "armedAt", "stillSince", "answeredNearAt", "lastPingAt"]
        for key in added { object.removeValue(forKey: key) }
        let old = try JSONSerialization.data(withJSONObject: object)
        var policy = try JSONDecoder().decode(WatchTrackingPolicy.self, from: old)
        _ = policy.handle(.tick, at: at(300))
        #expect(policy.state == .dormant)
    }

    @Test func survivesPersistence() throws {
        var policy = armedA()
        _ = policy.handle(.tick, at: at(200))
        _ = policy.handle(.enteredZone, at: at(210))
        var restored = try JSONDecoder().decode(WatchTrackingPolicy.self, from: JSONEncoder().encode(policy))
        #expect(restored == policy)
        #expect(restored.handle(.launched(bootID: "boot-2"), at: at(220)) == [.postReArmNotification])
    }
}
