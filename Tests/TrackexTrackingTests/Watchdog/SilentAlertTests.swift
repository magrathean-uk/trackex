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
}
