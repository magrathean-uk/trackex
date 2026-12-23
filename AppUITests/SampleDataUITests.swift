import XCTest

/// Sample data (item 12G), reached through the production "Try with Sample Data" action on Welcome, or the
/// Debug-only launch argument (literal equal to `DemoMode.uiTestArgument` in the app, which lasts one launch):
/// the map's chip, Days over fictional days, Settings with only "Connect your own hub" and About, and leaving it.
/// Nothing here records or deletes.
extension TrackexAppUITests {
    /// "Try with Sample Data" on Welcome, on the fresh phone the run starts with (named to run before
    /// `testMapDaysSettingsAndDeletion` pairs it): sample data opens on the map, "Connect your own hub" reopens
    /// onboarding at Privacy (Step 2 of 8), since Location was never asked, and Back returns to
    /// Welcome so the next test walks first run whole.
    func testFirstRunSampleDataEntryAndExit() throws {
        executionTimeAllowance = 240
        let app = XCUIApplication()
        app.launch()
        let sample = app.buttons["onboarding.sample"]
        XCTAssertTrue(sample.waitForExistence(timeout: 30), "Welcome offers Try with sample data")
        sample.tap()
        XCTAssertTrue(app.descendants(matching: .any)["map.sampleChip"].firstMatch.waitForExistence(timeout: 20),
                      "a fresh phone enters sample data and lands on the map")
        XCTAssertFalse(app.descendants(matching: .any)["onboarding.sampleRefused"].exists, "entry was not refused")
        // Location is not granted on a fresh phone, but sample data records nothing: no stop badge on Settings.
        let settingsTab = tabButton(app, "tab.settings", "Settings")
        XCTAssertFalse((settingsTab.value as? String ?? "").contains("Tracking stopped") || settingsTab.label.contains("1"),
                       "no stop badge in sample data (\(settingsTab.label), \(settingsTab.value as? String ?? ""))")

        selectTab(app, "tab.settings", "Settings")
        let connect = app.descendants(matching: .any)["settings.connectHub"].firstMatch
        XCTAssertTrue(connect.waitForExistence(timeout: 10), "Settings offers Connect your own hub")
        connect.tap()
        let progress = app.descendants(matching: .any)["onboarding.progress"].firstMatch
        XCTAssertTrue(waitForLabel(progress, "Step 2 of 8", timeout: 15), "leaving reopens onboarding at Privacy")
        XCTAssertFalse(tabButton(app, "tab.map", "Map").exists, "nothing of the tabs is left")

        let back = app.buttons["onboarding.back"]
        for step in [1] {
            XCTAssertTrue(back.waitForExistence(timeout: 10), "Back on step \(step + 1)")
            back.tap()
            XCTAssertTrue(waitForLabel(progress, "Step \(step) of 8", timeout: 10), "Back reaches step \(step)")
        }
    }

    private func waitForLabel(_ element: XCUIElement, _ label: String, timeout: TimeInterval) -> Bool {
        let match = NSPredicate(format: "label == %@", label)
        return XCTWaiter().wait(for: [expectation(for: match, evaluatedWith: element)], timeout: timeout) == .completed
    }

    func testSampleData() throws {
        executionTimeAllowance = 240
        let app = XCUIApplication()
        try launchPaired(app, location: "always", extra: ["-trackexUITestSampleData", "on"])
        selectTab(app, "tab.map", "Map")
        let chip = app.descendants(matching: .any)["map.sampleChip"].firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 15), "the map shows the Sample data chip")
        designShot(app, "design-sample-map")

        selectTab(app, "tab.days", "Days")
        let days = app.buttons.matching(identifier: "days.row")
        XCTAssertTrue(days.firstMatch.waitForExistence(timeout: 20), "sample days are listed")
        designShot(app, "design-sample-days")

        selectTab(app, "tab.settings", "Settings")
        let connect = app.descendants(matching: .any)["settings.connectHub"].firstMatch
        XCTAssertTrue(connect.waitForExistence(timeout: 10), "Settings offers Connect your own hub")
        XCTAssertFalse(app.descendants(matching: .any)["settings.importHealth"].exists, "no import in sample data")
        XCTAssertFalse(app.descendants(matching: .any)["settings.delete"].exists, "no deletion in sample data")
        designShot(app, "design-sample-settings")

        connect.tap()
        let gone = XCTWaiter().wait(
            for: [expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: connect)], timeout: 10)
        XCTAssertEqual(gone, .completed, "leaving sample data removes its Settings")

        // Leaving reopens onboarding (Hub setup on a fresh phone; this simulator is paired, so the flow resumes at
        // the connection test). Finish it again so the next test finds the tabs.
        let progress = app.descendants(matching: .any)["onboarding.progress"].firstMatch
        XCTAssertTrue(progress.waitForExistence(timeout: 15), "leaving sample data reopens onboarding")
        let invite = ProcessInfo.processInfo.environment["TRACKEX_INVITE"] ?? ""
        let (_, seen) = walkOnboarding(app, invite: invite)
        XCTAssertTrue(waitForTab(app, "tab.map", "Map", timeout: 10), "onboarding ends on the Map tab again")
        XCTAssertFalse(seen.contains(1), "the reopened onboarding does not start at Welcome (\(seen.sorted()))")
    }
}
