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

    /// Build 14 pilot: with notifications not allowed every push tried an add that failed and logged it.
    @Test func whileNotificationsAreRefusedNothingIsTriedAndOnlyTheChangeIsLogged() async {
        let rig = make()
        let (dog, centre, log, clock) = (rig.dog, rig.centre, rig.log, rig.clock)
        centre.refuse("not_determined")
        dog.trackingActivityChanged(.moving)
        await dog.notificationsSettled()
        for minute in 1...30 {
            clock.now += 60
            dog.recordedPhoneFix(WatchdogFixtures.point(metresNorth: Double(minute) * 50, at: TimeInterval(minute * 60)))
            await dog.notificationsSettled()
        }
        #expect(centre.scheduledIdentifiers.isEmpty)
        #expect(silentLines(log) == ["armed", "notifications_refused"])
        #expect(log.events.allSatisfy { $0.fields["watchdog"] != .string("notification") }, "no refused add is logged")
        #expect(centre.refusalReads == 31)

        // Allowed again: the next push schedules the alert and the change is logged once.
        centre.refuse(nil)
        clock.now += 60
        dog.recordedPhoneFix(WatchdogFixtures.point(metresNorth: 2000, at: 31 * 60))
        await dog.notificationsSettled()
        clock.now += 60
        dog.recordedPhoneFix(WatchdogFixtures.point(metresNorth: 2050, at: 32 * 60))
        await dog.notificationsSettled()
        #expect(centre.scheduledIdentifiers == [WatchdogIdentifiers.silentAlert, WatchdogIdentifiers.silentAlert])
        #expect(silentLines(log) == ["armed", "notifications_refused", "notifications_allowed", "pushed"])
    }

    @Test(arguments: [TrackingActivity.QuietReason.pause, .zoneSleep, .stop])
    func legitimateQuietCancelsWithItsReason(reason: TrackingActivity.QuietReason) async {
        let rig = make()
        let (dog, centre, log, clock) = (rig.dog, rig.centre, rig.log, rig.clock)
        dog.trackingActivityChanged(.moving)
        await dog.notificationsSettled()
        #expect(centre.standing == [WatchdogIdentifiers.silentAlert], "scheduled, so the quiet has something to take back")
        dog.trackingActivityChanged(.quiet(reason))
        await settle("taken back") { centre.standing.isEmpty }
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
        await dog.notificationsSettled()
        #expect(centre.standing == [WatchdogIdentifiers.silentAlert], "scheduled, so the stop has something to take back")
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
        // The first arm already removed the identifier once, so only a further removal is the stop's.
        let removals = { centre.base.removedIdentifiers.filter { $0 == WatchdogIdentifiers.silentAlert }.count }
        let removedBefore = removals()
        let stopped = dog.trackingStopped()
        await settle("removed while the push is held") { removals() > removedBefore }
        #expect(centre.isHeld)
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

/// R1-ALERTS round 4: a stale Location alert is never added or is taken back, an older add never closes a
/// newer episode, and Stop and exit removes an add accepted after its first removal.
@MainActor
@Suite struct SilentAlertRaceTests {

    /// The current authorisation as a test sets it.
    final class Access {
        var value: LocationAuthorization?
    }

    private func locationAdds(_ centre: GatedWatchdogCentre) -> Int {
        centre.base.scheduledIdentifiers.filter { $0 == WatchdogIdentifiers.locationAlert }.count
    }

    /// A While Using check held in the notification settings read while Always comes back (no newer check
    /// has run yet): re-read right before the add, the alert is not added at all.
    @Test func aDowngradeAlertIsNotAddedOnceAlwaysIsBack() async {
        let centre = GatedWatchdogCentre()
        let access = Access()
        access.value = .whenInUse
        let log = RecordingLog()
        let dog = PhoneWatchdog(centre: centre, currentAuthorization: { access.value }, log: log)
        centre.holdSchedules()
        let downgrade = Task { await dog.checkLocationAccess(.whenInUse, trigger: "unlock") }
        await settle("downgrade held") { centre.isHeld }
        access.value = .always
        centre.release()
        await downgrade.value
        #expect(locationAdds(centre) == 0)
        #expect(!dog.episode.isLocationEpisodeOpen())
        #expect(log.events.contains { $0.fields["result"] == .string("withdrawn") })
    }

    /// The add landed but its completion came back after Always was restored: it is taken back then.
    @Test func aDowngradeAlertThatLandedIsTakenBackWhenItsAddReturns() async {
        let centre = GatedWatchdogCentre()
        let access = Access()
        access.value = .whenInUse
        let dog = PhoneWatchdog(centre: centre, currentAuthorization: { access.value })
        centre.holdAfterAdd()
        let downgrade = Task { await dog.checkLocationAccess(.whenInUse, trigger: "unlock") }
        await settle("add landed, completion held") { centre.isHeld }
        #expect(centre.delivered.contains { $0.identifier == WatchdogIdentifiers.locationAlert })
        access.value = .always
        centre.release()
        await downgrade.value
        #expect(centre.delivered.allSatisfy { $0.identifier != WatchdogIdentifiers.locationAlert })
        #expect(!dog.episode.isLocationEpisodeOpen())
    }

    /// An older alert withdrawn right before its add, because a newer check reopened the episode (Always
    /// restored, then Location switched off and its alert posted), leaves the newer episode open: the next
    /// denied wake does not post again.
    @Test func anOlderWithdrawnAlertLeavesANewerEpisodeOpen() async {
        let centre = GatedWatchdogCentre()
        let dog = PhoneWatchdog(centre: centre)
        centre.holdSchedules()
        let old = Task { await dog.checkLocationAccess(.whenInUse, trigger: "unlock") }
        await settle("old add held") { centre.isHeld }
        centre.stopHolding()
        await dog.checkLocationAccess(.always, trigger: "authorization_change")
        await dog.checkLocationAccess(.denied, trigger: "authorization_change")
        #expect(locationAdds(centre) == 1)
        centre.release()
        await old.value
        #expect(dog.episode.isLocationEpisodeOpen())
        await dog.checkLocationAccess(.denied, trigger: "unlock")
        #expect(locationAdds(centre) == 1)
    }

    /// The same newer episode, but the older add was tried and refused, and only its answer comes late: it does
    /// not close the newer episode either.
    @Test func anOlderFailedAddLeavesANewerEpisodeOpen() async {
        let centre = GatedWatchdogCentre()
        let log = RecordingLog()
        let dog = PhoneWatchdog(centre: centre, log: log)
        let failures = { log.events.filter { $0.fields["result"] == .string("failed") }.count }
        centre.base.failNextAdds(1)
        centre.holdAfterAdd()
        let old = Task { await dog.checkLocationAccess(.whenInUse, trigger: "unlock") }
        await settle("refused, answer held") { centre.isHeld }
        centre.stopHolding()
        await dog.checkLocationAccess(.always, trigger: "authorization_change")
        await dog.checkLocationAccess(.denied, trigger: "authorization_change")
        #expect(locationAdds(centre) == 1, "only the newer alert was added")
        #expect(failures() == 0)
        centre.release()
        await old.value
        #expect(failures() == 1, "the older add did fail")
        #expect(dog.episode.isLocationEpisodeOpen())
        await dog.checkLocationAccess(.denied, trigger: "unlock")
        #expect(locationAdds(centre) == 1)
    }

    /// Stop and exit: the centre accepts a held push's add after the stop's first removal and holds its
    /// completion. The stop waits (bounded) and removes it again, and finishes while the completion is
    /// still held.
    @Test func aStopRemovesAnAddAcceptedAfterItsFirstRemoval() async {
        let centre = GatedWatchdogCentre()
        let clock = SilentAlertTests.Clock()
        let dog = PhoneWatchdog(centre: centre, clock: { clock.now })
        dog.stopSettle = .milliseconds(200)
        dog.trackingActivityChanged(.moving)
        await dog.notificationsSettled()
        centre.holdSchedules()
        clock.now += 60
        dog.usableFixReceived()
        await settle("push held") { centre.isHeld }
        let removedBefore = centre.base.removedIdentifiers.count
        let stopped = dog.trackingStopped()
        await settle("first removal") { centre.base.removedIdentifiers.count > removedBefore }
        // The daemon accepts the held add now; its completion stays held past the stop.
        await centre.base.schedule(PhoneWatchdog.silentNotification)
        let done = Flag()
        Task { @MainActor in
            await stopped.value
            done.set()
        }
        await settle("stop finished while the completion is held") { done.isSet }
        #expect(centre.isHeld)
        #expect(centre.delivered.allSatisfy { $0.identifier != WatchdogIdentifiers.silentAlert })
        centre.release()
        await dog.notificationsSettled()
    }
}
