import Foundation
import Testing
import TrackexCore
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

@Suite struct WatchTrackingPolicyTests {
    @Test func startsIdleWithoutALocationSession() {
        let policy = WatchTrackingPolicy(staleAfter: 180)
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
        _ = reconfigured.handle(.configure(staleAfter: 600), at: at(30))
        _ = reconfigured.handle(.tick, at: at(300))
        #expect(reconfigured.state == .dormant)
        takeOver(&reconfigured, at: 601)
        #expect(reconfigured.state == .full)
    }

    /// A heartbeat is still fresh at exactly the configured age and stale one second later. Each side of the
    /// boundary has its own policy, so a ping or wait on one cannot affect the other.
    @Test(arguments: [60.0, 300, 600] as [TimeInterval])
    func aConfiguredHeartbeatGoesStaleJustAfterItsExactAge(staleAfter: TimeInterval) {
        var present = armedA()
        _ = present.handle(.configure(staleAfter: staleAfter), at: at(30))
        #expect(present.handle(.moving, at: at(staleAfter)) == [])
        #expect(!present.phoneAbsent && !present.isPhoneAbsent(at: at(staleAfter)))
        #expect(!present.isTakeoverPending)

        var absent = armedA()
        _ = absent.handle(.configure(staleAfter: staleAfter), at: at(30))
        #expect(absent.handle(.moving, at: at(staleAfter + 1)) == [.sendPresencePing])
        #expect(absent.phoneAbsent && absent.isTakeoverPending)
        #expect(absent.state == .dormant)
    }

    @Test func enteringAndLeavingAZoneSleepsAndWakesTheGPS() {
        var policy = armedA()
        takeOver(&policy, at: 200)
        #expect(policy.handle(.enteredZone, at: at(240)) == [])
        #expect(policy.state == .zoneSleep)
        #expect(policy.locationDemand == .sleeping)
        #expect(policy.handle(.leftZone, at: at(250)) == [])
        #expect(policy.state == .full)

        // Inside a zone when the phone goes missing: no takeover until the watch leaves the zone (below).
        var inside = armedA()
        _ = inside.handle(.enteredZone, at: at(10))
        #expect(inside.state == .dormant)
        takeOver(&inside, at: 200)
        #expect(inside.state == .dormant && inside.heldInZoneSince == at(230))
        #expect(inside.handle(.heartbeat, at: at(300)) == [])
        #expect(inside.state == .dormant && inside.heldInZoneSince == nil)
        _ = inside.handle(.leftZone, at: at(310))
        #expect(inside.state == .dormant)
    }

    /// Build 11: four false outings at home, each a ping whose wait ran out while the phone, a few metres away,
    /// was asleep and answered only when iOS next ran its app.
    @Test func aWaitRunningOutInsideAZoneHoldsTheTakeoverUntilTheWatchLeaves() {
        var policy = armedA()
        _ = policy.handle(.enteredZone, at: at(10))
        _ = policy.handle(.tick, at: at(181))
        #expect(policy.handle(.moving, at: at(190)) == [.sendPresencePing])
        #expect(policy.handle(.presenceTimeout, at: at(220)) == [])
        #expect(policy.state == .dormant && !policy.isTakeoverPending)
        #expect(policy.heldInZoneSince == at(220))
        // Moving about inside the zone asks nothing more and takes nothing over.
        #expect(policy.handle(.moving, at: at(225)) == [])
        #expect(policy.handle(.tick, at: at(235)) == [])
        #expect(policy.state == .dormant && !policy.isTakeoverPending)
        // Leaving takes over at the exit itself, with no second ping or wait.
        #expect(policy.handle(.leftZone, at: at(240)) == [])
        #expect(policy.state == .full && policy.phoneAbsent && policy.elsewhereSince == at(240))
        #expect(policy.heldInZoneSince == nil && !policy.isTakeoverPending)
    }

    /// Review of round 1: the phone absent, the first wait runs out inside the zone (ping at 0 s, timeout at 30 s),
    /// the watch leaves at 60 s, gets no answer and is detected back inside at 82 s. The outing is recorded from
    /// the exit, and the re-entry is zone sleep within it, not a return to dormant. A second 30 s wait outside
    /// would have put the first point over 330 m beyond the exit at 11 m/s.
    @Test func leavingAZoneAfterAHeldWaitRecordsFromTheExitAndSurvivesAQuickReEntry() throws {
        var policy = armedA()
        _ = policy.handle(.enteredZone, at: at(10))
        _ = policy.handle(.tick, at: at(181))
        #expect(policy.handle(.moving, at: at(190)) == [.sendPresencePing])
        let ping = try #require(policy.activePing)
        _ = policy.handle(.presenceTimeout, at: at(220))
        #expect(policy.heldInZoneSince == at(220))
        _ = policy.handle(.leftZone, at: at(250))
        #expect(policy.state == .full && policy.locationDemand == .full)
        #expect(policy.elsewhereSince == at(250))
        _ = policy.handle(.enteredZone, at: at(272))
        #expect(policy.state == .zoneSleep)
        #expect(policy.handle(.presenceTimeout, at: at(280)) == [])
        #expect(policy.handle(.tick, at: at(280)) == [])
        #expect(policy.state == .zoneSleep && policy.heldInZoneSince == nil)
        _ = policy.handle(.leftZone, at: at(300))
        #expect(policy.state == .full)
        // The unanswered ping is still the one a late answer matches; its heartbeat ends the stretch.
        #expect(policy.activePing?.id == ping.id)
        #expect(policy.handle(.heartbeat, at: at(800)) == [.flush])
        #expect(policy.state == .dormant)
    }

    /// Review of round 1: full tracking at 0.2 m/s, an accurate fix a second, run through the watch's spacing as
    /// `WatchTracker` does (only a spaced point is `keptPoint`). The held points every 50 s must not starve the
    /// movement evidence: at 600 s the wearer is still walking and tracking must go on.
    @Test func aSlowWalkWithHeldPointsKeepsFullTracking() {
        var policy = armedA()
        takeOver(&policy, at: 200)
        #expect(policy.state == .full)
        let metresPerDegree = Contract.earthRadiusMetres * Double.pi / 180
        var spacing = PointSpacing()
        for second in 0...900 {
            let now = at(230 + Double(second))
            let fix = Point(timestamp: now, utcOffsetMinutes: 0, latitude: 50 + 0.2 * Double(second) / metresPerDegree,
                            longitude: 10, altitude: nil, horizontalAccuracy: 3, speed: 0.2, course: 0, source: .watch)
            if spacing.keep(fix, holdAfter: PointSpacing.watchHoldSeconds) == .spaced { _ = policy.handle(.keptPoint, at: now) }
            _ = policy.handle(.tick, at: now)
            #expect(policy.state == .full, "tracking ended at \(second) s")
            if policy.state != .full { break }
        }
    }

    @Test func aHeartbeatOrANearAnswerEndsTheHold() throws {
        var policy = armedA()
        _ = policy.handle(.enteredZone, at: at(10))
        _ = policy.handle(.moving, at: at(190))
        let ping = try #require(policy.activePing)
        _ = policy.handle(.presenceTimeout, at: at(220))
        #expect(policy.heldInZoneSince != nil)
        // The late near answer to the same ping: the phone counts as present, and leaving starts nothing.
        #expect(policy.handle(presenceAnswer(ping.id, near: true), at: at(300)) == [])
        #expect(policy.heldInZoneSince == nil && !policy.phoneAbsent)
        #expect(policy.handle(.leftZone, at: at(310)) == [])
        #expect(policy.state == .dormant)
    }

    @Test func aHoldSurvivesPersistence() throws {
        var policy = armedA()
        _ = policy.handle(.enteredZone, at: at(10))
        takeOver(&policy, at: 190)
        var restored = try JSONDecoder().decode(WatchTrackingPolicy.self, from: JSONEncoder().encode(policy))
        #expect(restored.heldInZoneSince == at(220))
        #expect(restored.handle(.moving, at: at(400)) == [])
        #expect(restored.handle(.leftZone, at: at(410)) == [])
        #expect(restored.state == .full && restored.elsewhereSince == at(410))
    }

    @Test func onlyActiveRecordingSchedulesACheck() {
        var policy = armedA()
        #expect(!policy.needsRecordingCheck)
        #expect(policy.handle(.tick, at: at(7_500)) == [])
        #expect(policy.state == .dormant)
        #expect(!policy.needsRecordingCheck)

        takeOver(&policy, at: 7_501)
        #expect(policy.needsRecordingCheck)
        _ = policy.handle(.enteredZone, at: at(7_550))
        #expect(policy.state == .zoneSleep)
        #expect(!policy.needsRecordingCheck)
        _ = policy.handle(.leftZone, at: at(7_580))
        #expect(policy.needsRecordingCheck)
        #expect(policy.handle(.launched(bootID: "boot-2"), at: at(7_600)) == [.postReArmNotification])
        #expect(!policy.needsRecordingCheck)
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
        var policy = WatchTrackingPolicy(staleAfter: 180)
        #expect(policy.handle(.launched(bootID: "boot-1"), at: t0) == [])
        #expect(policy.handle(.launched(bootID: "boot-2"), at: at(10)) == [])
        #expect(policy.state == .idle)
        _ = policy.handle(.arm, at: at(20))
        _ = policy.handle(.stopPressed, at: at(30))
        #expect(policy.handle(.launched(bootID: "boot-3"), at: at(40)) == [])
        #expect(policy.state == .stopped)
    }

    @Test func stopPressedFlushesAndStops() {
        var policy = armedA()
        takeOver(&policy, at: 200)
        #expect(policy.handle(.stopPressed, at: at(300)) == [.flush])
        #expect(policy.state == .stopped)
        #expect(policy.handle(.stopPressed, at: at(30)) == [])
    }

    @Test func leavingAZoneAfterALongSleepResumesFullTracking() {
        var policy = armedA()
        takeOver(&policy, at: 200)
        _ = policy.handle(.enteredZone, at: at(240))
        #expect(policy.state == .zoneSleep)
        #expect(policy.handle(.leftZone, at: at(2000)) == [])
        #expect(policy.state == .full)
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

    @Test func stoppingDropsAPendingTakeover() {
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
        let added = ["lastMovement", "activePing", "elsewhereSince", "armedAt", "stillSince", "answeredNearAt", "lastPingAt",
                     "heldInZoneSince"]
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
    @Test func stopAndRearmAfterRestartIsNotPausedByLaterTicks() {
        var policy = armedA()
        #expect(policy.handle(.launched(bootID: "boot-2"), at: at(300)) == [.postReArmNotification])
        _ = policy.handle(.stopPressed, at: at(310))
        _ = policy.handle(.arm, at: at(320))
        _ = policy.handle(.tick, at: at(420))
        #expect(policy.state == .dormant)
    }
}
