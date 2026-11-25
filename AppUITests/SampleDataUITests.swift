import XCTest

/// Sample data (item 12G), reached through the Debug-only launch argument (literal equal to
/// `DemoMode.uiTestArgument` in the app, which lasts one launch): the map's chip, Days over fictional days,
/// Settings with only "Connect your own hub" and About, and leaving it. Nothing here records or deletes.
extension TrackexAppUITests {
    func testSampleData() throws {
        executionTimeAllowance = 240
        let app = XCUIApplication()
        try launchPaired(app, location: "always", extra: ["-trackexUITestSampleData", "on"])
        selectTab(app, "tab.map", "Map")
        let chip = app.descendants(matching: .any)["map.sampleChip"].firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 15), "the map shows the Sample data chip")
        designShot(app, "design-sample-map")

        selectTab(app, "tab.days", "Days")
        XCTAssertFalse(app.descendants(matching: .any)["days.empty"].waitForExistence(timeout: 5), "sample days are listed")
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
    }
}
