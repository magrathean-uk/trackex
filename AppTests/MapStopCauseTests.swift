import CoreLocation
import Testing
@testable import Trackex

/// The stop banner's cause for each Location setting, and whether the status dot treats tracking as running.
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
        #expect(setting.allowsTracking == (authorisation == .authorizedAlways && accuracy == .fullAccuracy))
    }

    @Test func messages() {
        #expect(MapStopCause.whileUsing.message == "Location is set to While Using")
        #expect(MapStopCause.locationOff.message == "Location is off")
        #expect(MapStopCause.preciseOff.message == "Precise location is off")
        #expect(MapStopCause.notSetUp.message == "Location is not set up")
    }

    /// The UI tests' launch argument names each state; anything else, or no value, leaves iOS in charge.
    @Test func uiTestLaunchArgument() {
        let argument = LocationSetting.uiTestArgument
        #expect(LocationSetting.uiTestOverride([argument, "always"])?.allowsTracking == true)
        let causes = ["whileUsing", "off", "preciseOff"].map { value in
            LocationSetting.uiTestOverride(["app", argument, value]).flatMap(MapStopCause.init)
        }
        #expect(causes == [.whileUsing, .locationOff, .preciseOff])
        #expect(LocationSetting.uiTestOverride([argument, "never"]) == nil)
        #expect(LocationSetting.uiTestOverride([argument]) == nil)
        #expect(LocationSetting.uiTestOverride(["app"]) == nil)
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
        #expect(cause?.fixRearms == true)
    }

    @Test func permissionCauseLeads() {
        let cause = MapStopCause.current(location: whileUsing, runtimeStopped: true)
        #expect(cause == .whileUsing)
        #expect(cause?.fixRearms == false)
    }

    @Test func healthyOrUnknown() {
        #expect(MapStopCause.current(location: always, runtimeStopped: false) == nil)
        #expect(MapStopCause.current(location: nil, runtimeStopped: false) == nil)
        #expect(MapStopCause.current(location: nil, runtimeStopped: true) == .paused)
    }
}
