import XCTest

/// Build 13 states the seeded hub cannot produce, reached through the app's Debug-only UI-test launch
/// arguments (literals equal `DaysUITest.argument`, `NetworkPath.uiTestArgument` and
/// `UITestArguments.tracking` in the app): Days empty, unreachable, offline without and with saved days;
/// Settings with a confirmed runtime stop and asleep in a zone; Import GPX focused on Files; Export a day
/// opening the Day with its details. Nothing here deletes data.
extension TrackexAppUITests {
    private struct DaysCase {
        let extra: [String]
        let identifier: String
        let text: String
        let shot: String
    }

    func testStatesAndFocus() throws {
        executionTimeAllowance = 300
        let app = XCUIApplication()
        let offline = ["-trackexUITestNetwork", "offline"]
        let cases = [
            DaysCase(extra: ["-trackexUITestDays", "empty"], identifier: "days.empty", text: "No days yet", shot: "design-days-empty"),
            DaysCase(
                extra: ["-trackexUITestDays", "unreachable"], identifier: "days.unavailable", text: "Hub unreachable",
                shot: "design-days-unreachable"),
            DaysCase(
                extra: ["-trackexUITestDays", "unreachable"] + offline, identifier: "days.unavailable", text: "Offline",
                shot: "design-days-offline"),
            DaysCase(
                extra: ["-trackexUITestDays", "saved"] + offline, identifier: "days.saved", text: "Offline",
                shot: "design-days-offline-saved")
        ]
        for item in cases { try checkDaysState(app, item) }
        try checkTrackingStates(app)
        checkImportFocusAndChooser(app)
    }

    private func checkDaysState(_ app: XCUIApplication, _ item: DaysCase) throws {
        try launchPaired(app, location: "always", extra: item.extra)
        selectTab(app, "tab.map", "Map")
        let mapIdentifier = switch item.identifier {
        case "days.empty": "map.historyEmpty"
        case "days.saved": "map.historySaved"
        default: "map.historyUnavailable"
        }
        XCTAssertTrue(app.descendants(matching: .any)[mapIdentifier].firstMatch.waitForExistence(timeout: 30))
        if mapIdentifier == "map.historyUnavailable" {
            XCTAssertTrue(app.buttons["map.historyRetry"].exists)
        } else if mapIdentifier == "map.historyEmpty" {
            XCTAssertTrue(app.buttons["map.speedLegend.toggle"].isHittable)
            designShot(app, "design-map-empty")
        }
        selectTab(app, "tab.days", "Days")
        let state = app.descendants(matching: .any)[item.identifier].firstMatch
        XCTAssertTrue(state.waitForExistence(timeout: 30), "Days shows \(item.identifier)")
        let text = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", item.text)).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 10) || state.label.contains(item.text),
                      "\(item.identifier) says \(item.text) (saw \(state.label))")
        if item.identifier == "days.unavailable" {
            XCTAssertTrue(app.buttons["days.retry"].exists || app.buttons["Try again"].exists, "Try again")
        }
        designShot(app, item.shot)
    }

    private func checkTrackingStates(_ app: XCUIApplication) throws {
        // A confirmed runtime stop: badged Settings, "Recording is paused" and one plain Fix.
        try launchPaired(app, location: "always", extra: ["-trackexUITestTracking", "paused"])
        selectTab(app, "tab.map", "Map")
        let settingsTab = tabButton(app, "tab.settings", "Settings")
        // How the system exposes a tab badge is not ours to fix: report a miss without stopping the test.
        continueAfterFailure = true
        XCTAssertTrue((settingsTab.value as? String ?? "").contains("Tracking stopped") || settingsTab.label.contains("1"),
                      "the Settings tab is badged (\(settingsTab.label), \(settingsTab.value as? String ?? ""))")
        continueAfterFailure = false
        selectTab(app, "tab.settings", "Settings")
        expectStopCard(app, cause: "Recording is paused")
        designShot(app, "design-settings-paused")

        // Asleep in a zone: no badge, no Fix.
        try launchPaired(app, location: "always", extra: ["-trackexUITestTracking", "zoneSleep"])
        selectTab(app, "tab.settings", "Settings")
        let state = app.descendants(matching: .any)["settings.state"].firstMatch
        XCTAssertTrue(state.waitForExistence(timeout: 10), "the tracking card")
        let sleeping = XCTWaiter().wait(
            for: [expectation(for: NSPredicate(format: "label CONTAINS 'Sleeping in a zone'"), evaluatedWith: state)],
            timeout: 10)
        XCTAssertEqual(sleeping, .completed, "the card says Sleeping in a zone (saw \(state.label))")
        XCTAssertFalse(app.buttons["settings.fix"].exists, "no Fix during a zone sleep")
        designShot(app, "design-settings-zone-sleep")
    }

    /// From the zone-sleep launch's Settings.
    private func checkImportFocusAndChooser(_ app: XCUIApplication) {
        // Import GPX opens Import at Files.
        openSettingsRow(app, "settings.importGPX", title: "Import")
        XCTAssertTrue(app.buttons["Choose GPX files"].waitForExistence(timeout: 10), "Import shows Files")
        XCTAssertTrue(app.buttons["Choose GPX files"].isHittable, "Files is in view")
        designShot(app, "design-import-files")
        goBack(app, from: "Import")

        // Export GPX > Export a day lists text rows (date and distance) and opens that Day with its details.
        openSettingsRow(app, "settings.export", title: "Export a day")
        let row = app.buttons.matching(identifier: "days.row").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "Export a day lists dates")
        row.tap()
        let sheet = app.descendants(matching: .any).matching(identifier: "day.detailsSheet").firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 30), "the Day opens with its details")
        designShot(app, "design-chooser-day-details")
        app.buttons["day.detailsDone"].tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10), "details close")
    }
}
