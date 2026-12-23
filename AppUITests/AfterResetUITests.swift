import XCTest

/// The second test call of `tools/e2e/ui-test.sh`, after the suite ended with a reset. The script has by then checked
/// the app's data container, allowed Location for real (no `-trackexUITestLocation` here) and started a synthetic
/// drive in the simulator; afterwards it asks the hub for the points of that drive.
extension TrackexAppUITests {
    /// How long the app stays in front after setup: the first points and their upload take seconds, the rest is for a
    /// busy host.
    private static let recordingTime: TimeInterval = 90

    /// The phone starts again like a new one: it pairs with a new invitation, the zone from before the reset does
    /// not come back from the Keychain, and it records and uploads without anything in the app standing in for iOS.
    func testAfterResetTheAppRecordsAndUploads() throws {
        guard let invite = ProcessInfo.processInfo.environment["TRACKEX_INVITE_AFTER_RESET"] else {
            throw XCTSkip("runs only after the reset, started by tools/e2e/ui-test.sh")
        }
        executionTimeAllowance = 300
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["onboarding.sample"].waitForExistence(timeout: 30), "a reset phone shows Welcome")
        pairAndFinishOnboarding(app, invite: invite)

        selectTab(app, "tab.settings", "Settings")
        XCTAssertTrue(app.descendants(matching: .any)["settings.header"].firstMatch.waitForExistence(timeout: 10),
                      "the tracking card")
        XCTAssertFalse(app.buttons["settings.fix"].exists, "Location is allowed, so the phone records")
        openSettingsRow(app, "settings.zones", title: "Zones")
        XCTAssertTrue(app.buttons["zones.addHere"].waitForExistence(timeout: 10), "Zones offers Add zone here")
        let oldZone = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Zone 1")).firstMatch
        XCTAssertFalse(oldZone.waitForExistence(timeout: 10), "the zone from before the reset stays deleted")
        goBack(app, from: "Zones")

        selectTab(app, "tab.map", "Map")
        Thread.sleep(forTimeInterval: Self.recordingTime)
        XCTAssertEqual(app.state, .runningForeground, "the app is still running")
    }
}
