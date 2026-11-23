import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// The pre-armed "Tracking is off" alert (DEC 23 Nov 22:40): pending while the phone records movement,
/// pushed by stored fixes, taken back whenever recording goes legitimately quiet.
@MainActor
@Suite struct SilentAlertTests {
    final class Clock {
        var now = Date(timeIntervalSince1970: 1_000_000)
    }

    struct Rig {
        let dog: PhoneWatchdog
        let centre: FakeWatchdogCentre
        let log: RecordingLog
        let clock: Clock
    }

    private func make() -> Rig {
        let centre = FakeWatchdogCentre()
        let log = RecordingLog()
        let clock = Clock()
        return Rig(dog: PhoneWatchdog(centre: centre, log: log, clock: { clock.now }), centre: centre, log: log, clock: clock)
    }

    private func silentLines(_ log: RecordingLog) -> [String] {
        log.events.filter { $0.fields["watchdog"] == .string("silent_alert") }.map { event in
            var text = ""
            if case .string(let action)? = event.fields["action"] { text = action }
            if case .string(let reason)? = event.fields["reason"] { text += " " + reason }
            return text
        }
    }

    @Test func movingArmsTenMinutesAheadAndFixesPushItRateLimited() async {
        let rig = make()
        let (dog, centre, log, clock) = (rig.dog, rig.centre, rig.log, rig.clock)
        dog.trackingActivityChanged(.moving)
        await dog.notificationsSettled()
        let armed = centre.delivered.first { $0.identifier == WatchdogIdentifiers.silentAlert }
        #expect(armed?.trigger == .after(seconds: 600))
        #expect(armed?.reason == .notRunningWhileMoving)
        #expect(armed?.title == "Tracking is off")
        // A fix 10 s later does not push; one 60 s after the arm does.
        clock.now += 10
        dog.recordedPhoneFix(WatchdogFixtures.point(metresNorth: 0, at: 10))
        clock.now += 50
        dog.recordedPhoneFix(WatchdogFixtures.point(metresNorth: 50, at: 60))
        await dog.notificationsSettled()
        #expect(centre.scheduledIdentifiers.filter { $0 == WatchdogIdentifiers.silentAlert }.count == 2)
        #expect(silentLines(log) == ["armed", "pushed"])
    }

    @Test(arguments: [TrackingActivity.QuietReason.pause, .zoneSleep, .stop])
    func legitimateQuietCancelsWithItsReason(reason: TrackingActivity.QuietReason) async {
        let rig = make()
        let (dog, centre, log, clock) = (rig.dog, rig.centre, rig.log, rig.clock)
        dog.trackingActivityChanged(.moving)
        dog.trackingActivityChanged(.quiet(reason))
        // Fixes after the quiet (a late commit) do not arm it again.
        clock.now += 120
        dog.recordedPhoneFix(WatchdogFixtures.point(metresNorth: 0, at: 120))
        await dog.notificationsSettled()
        #expect(centre.delivered.allSatisfy { $0.identifier != WatchdogIdentifiers.silentAlert })
        #expect(silentLines(log) == ["armed", "cancelled \(reason.rawValue)"])
    }

    @Test func explicitStopCancels() async {
        let rig = make()
        let (dog, centre, log) = (rig.dog, rig.centre, rig.log)
        dog.trackingActivityChanged(.moving)
        await dog.trackingStopped().value
        #expect(centre.delivered.allSatisfy { $0.identifier != WatchdogIdentifiers.silentAlert })
        #expect(silentLines(log) == ["armed", "cancelled stop"])
    }

    @Test func accessFineCancelsOnlyWhenNotRecordingMovement() async {
        let rig = make()
        let (dog, centre, log) = (rig.dog, rig.centre, rig.log)
        // A later wake with access fine takes back one an earlier process may have left, once.
        await dog.checkLocationAccess(.always, trigger: "presence_ping")
        await dog.checkLocationAccess(.always, trigger: "unlock")
        #expect(silentLines(log) == ["cancelled access_ok"])
        // While moving it stays: the fixes keep pushing it.
        dog.trackingActivityChanged(.moving)
        await dog.checkLocationAccess(.always, trigger: "foreground")
        await dog.notificationsSettled()
        #expect(centre.delivered.contains { $0.identifier == WatchdogIdentifiers.silentAlert })
    }

    @Test func locationAlertReplacesItAndTheNextFixRearms() async {
        let rig = make()
        let (dog, centre, log, clock) = (rig.dog, rig.centre, rig.log, rig.clock)
        dog.trackingActivityChanged(.moving)
        await dog.checkLocationAccess(.whenInUse, trigger: "unlock")
        await dog.notificationsSettled()
        #expect(centre.delivered.map(\.identifier) == [WatchdogIdentifiers.locationAlert])
        clock.now += 5
        dog.recordedPhoneFix(WatchdogFixtures.point(metresNorth: 0, at: 5))
        await dog.notificationsSettled()
        #expect(centre.delivered.contains { $0.identifier == WatchdogIdentifiers.silentAlert })
        #expect(silentLines(log) == ["armed", "cancelled location_alert", "armed"])
    }

    // MARK: R1-ALERTS round 3

    /// An open stay stores nothing while the phone stays within its radius, yet every usable fix there is
    /// healthy recording and pushes the alert.
    @Test func everyUsableFixInAnOpenStayIsReported() async {
        let rig = EngineRig(ScriptedLocationSource([
            Fix.event(at: 0, north: 0), Fix.event(at: 10, north: 40), .stationary(true), .stationary(false),
            Fix.event(at: 70, north: 45), Fix.event(at: 130, north: 50), Fix.event(at: 190, north: 42)
        ]))
        var seen: [String] = []
        rig.engine.onUsableFix = { seen.append("fix") }
        rig.engine.onActivity = { seen.append($0 == .moving ? "moving" : "quiet") }
        let points = await rig.run()
        #expect(points.allSatisfy { $0.timestamp <= Fix.time(10) || $0.event != nil }, "the stay stores no fix")
        #expect(rig.engine.stay != nil)
        let afterResume = seen[(seen.lastIndex(of: "moving") ?? 0)...]
        #expect(Array(afterResume) == ["moving", "fix", "fix", "fix"])
    }

    /// Fixes every 15 s for ten minutes inside an open stay keep the alert ahead: it is pushed every 60 s.
    @Test func usableFixesPushItWithoutAnyStoredPoint() async {
        let rig = make()
        let (dog, centre, clock) = (rig.dog, rig.centre, rig.clock)
        dog.trackingActivityChanged(.moving)
        await dog.notificationsSettled()
        for _ in 0..<40 {
            clock.now += 15
            dog.usableFixReceived()
            // Fixes come seconds apart, so each push reaches the centre before the next fix.
            await dog.notificationsSettled()
        }
        #expect(centre.scheduledIdentifiers.filter { $0 == WatchdogIdentifiers.silentAlert }.count == 11)
        #expect(silentLines(rig.log) == ["armed"] + Array(repeating: "pushed", count: 10))
    }

    /// A cancel is never queued behind a push held in the notification centre, and the held push's late
    /// add is taken back.
    @Test func aCancelIsNotOvertakenByAHeldPush() async {
        let centre = GatedWatchdogCentre()
        let clock = Clock()
        let dog = PhoneWatchdog(centre: centre, clock: { clock.now })
        dog.trackingActivityChanged(.moving)
        await dog.notificationsSettled()
        centre.holdSchedules()
        clock.now += 60
        dog.usableFixReceived()
        await settle("push held") { centre.isHeld }
        let removedBefore = centre.base.removedIdentifiers.count
        dog.trackingActivityChanged(.quiet(.zoneSleep))
        await settle("removed while the push is held") { centre.base.removedIdentifiers.count > removedBefore }
        #expect(centre.isHeld)
        centre.release()
        await dog.notificationsSettled()
        #expect(centre.delivered.allSatisfy { $0.identifier != WatchdogIdentifiers.silentAlert })
    }

    /// Stop and exit removes the pending alert even while a push is held.
    @Test func aStopRemovesItWhileAPushIsHeld() async {
        let centre = GatedWatchdogCentre()
        let clock = Clock()
        let dog = PhoneWatchdog(centre: centre, clock: { clock.now })
        dog.trackingActivityChanged(.moving)
        await dog.notificationsSettled()
        centre.holdSchedules()
        clock.now += 60
        dog.usableFixReceived()
        await settle("push held") { centre.isHeld }
        let stopped = dog.trackingStopped()
        await settle("removed while the push is held") {
            centre.base.removedIdentifiers.contains(WatchdogIdentifiers.silentAlert)
        }
        centre.release()
        await stopped.value
        #expect(centre.delivered.allSatisfy { $0.identifier != WatchdogIdentifiers.silentAlert })
    }

    /// A downgrade check held in the notification centre while a newer check finds Always restored: its
    /// late alert is taken back, and a Location alert is not shown in front once access is fine.
    @Test func aStaleDowngradeAlertIsTakenBack() async {
        let centre = GatedWatchdogCentre()
        let log = RecordingLog()
        let dog = PhoneWatchdog(centre: centre, log: log)
        centre.holdSchedules()
        let downgrade = Task { await dog.checkLocationAccess(.whenInUse, trigger: "unlock") }
        await settle("downgrade held") { centre.isHeld }
        await dog.checkLocationAccess(.always, trigger: "authorization_change")
        centre.release()
        await downgrade.value
        #expect(centre.delivered.allSatisfy { $0.identifier != WatchdogIdentifiers.locationAlert })
        #expect(log.events.contains { $0.fields["outcome"] == .string("retracted") })
        #expect(!PhoneWatchdog.presentable(WatchdogIdentifiers.locationAlert, authorization: .always))
        #expect(PhoneWatchdog.presentable(WatchdogIdentifiers.locationAlert, authorization: .denied))
        #expect(PhoneWatchdog.presentable(WatchdogIdentifiers.silentAlert, authorization: .always))
    }

    /// A Location alert that was not delivered is tried again on the next wake while access is still bad.
    @Test func aFailedLocationAlertIsRetriedOnTheNextWake() async {
        let rig = make()
        let (dog, centre, log) = (rig.dog, rig.centre, rig.log)
        centre.failNextAdds(1)
        await dog.checkLocationAccess(.denied, trigger: "unlock")
        #expect(centre.delivered.isEmpty)
        await dog.checkLocationAccess(.denied, trigger: "upload_session")
        #expect(centre.delivered.map(\.identifier) == [WatchdogIdentifiers.locationAlert])
        let outcomes = log.events.filter { $0.fields["watchdog"] == .string("location_check") }.map { $0.fields["outcome"] }
        #expect(outcomes == ["scheduled", "not_delivered", "scheduled"].map(DiagnosticsValue.string))
    }
}
