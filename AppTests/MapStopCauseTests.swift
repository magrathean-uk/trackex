import CoreLocation
import Testing
@testable import Trackex

/// The stop banner's cause for each Location setting.
@Suite struct MapStopCauseTests {
    @Test(arguments: [
        (CLAuthorizationStatus.authorizedWhenInUse, CLAccuracyAuthorization.fullAccuracy, MapStopCause?.some(.whileUsing)),
        (.authorizedWhenInUse, .reducedAccuracy, .whileUsing),
        (.denied, .fullAccuracy, .locationOff),
        (.restricted, .fullAccuracy, .locationOff),
        (.authorizedAlways, .reducedAccuracy, .preciseOff),
        (.authorizedAlways, .fullAccuracy, nil),
        (.notDetermined, .fullAccuracy, .notSetUp)
    ])
    func cause(authorisation: CLAuthorizationStatus, accuracy: CLAccuracyAuthorization, expected: MapStopCause?) {
        let setting = LocationSetting(authorisation: authorisation, accuracy: accuracy)
        #expect(MapStopCause(setting) == expected)
    }
}

/// Build 13: a confirmed runtime stop badges Settings as "Recording is paused" and Fix re-arms; a permission
/// cause still leads and opens the system settings.
@Suite struct RuntimeStopCauseTests {
    private let always = LocationSetting(authorisation: .authorizedAlways, accuracy: .fullAccuracy)
    private let whileUsing = LocationSetting(authorisation: .authorizedWhenInUse, accuracy: .fullAccuracy)

    @Test func runtimeStopWithLocationAllowed() {
        let cause = MapStopCause.current(location: always, runtimeStopped: true)
        #expect(cause == .paused)
        #expect(cause?.message == "Recording is paused")
    }

    @Test func permissionCauseLeads() {
        let cause = MapStopCause.current(location: whileUsing, runtimeStopped: true)
        #expect(cause == .whileUsing)
    }

    @Test func healthyOrUnknown() {
        #expect(MapStopCause.current(location: always, runtimeStopped: false) == nil)
        #expect(MapStopCause.current(location: nil, runtimeStopped: false) == nil)
        #expect(MapStopCause.current(location: nil, runtimeStopped: true) == .paused)
    }
}

/// Review 9 Dec F5: Location that was never asked (Continue Anyway, or sample data left before the Tracking page)
/// has no row in the system settings, so Fix asks for it; every other permission cause opens the system settings
/// and a confirmed runtime stop re-arms.
@Suite struct StopCauseFixActionTests {
    @Test func fixPerCause() {
        #expect(MapStopCause.notSetUp.fixAction == .requestLocation)
        #expect(MapStopCause.paused.fixAction == .rearm)
        for cause in [MapStopCause.whileUsing, .locationOff, .preciseOff] {
            #expect(cause.fixAction == .openSystemSettings)
        }
    }
}

/// Review 9 Dec F6: recording held for unsettled zones (a deferred hub skips onboarding's zone page) badges
/// Settings like a stop does, and the tracking card says recording is on hold.
@Suite struct SettingsBadgeTests {
    @Test func oneReasonOrMoreGivesOneBadge() {
        #expect(SettingsBadge.count(stopCause: nil, recordingHeld: false) == 0)
        #expect(SettingsBadge.count(stopCause: nil, recordingHeld: true) == 1)
        #expect(SettingsBadge.count(stopCause: .locationOff, recordingHeld: true) == 1)
        #expect(SettingsBadge.count(stopCause: nil, recordingHeld: false, uploadsOverdue: true) == 1)
        #expect(SettingsBadge.count(stopCause: .paused, recordingHeld: true, uploadsOverdue: true) == 1)
    }
}
