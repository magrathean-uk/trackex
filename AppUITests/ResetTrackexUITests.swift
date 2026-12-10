import XCTest

extension TrackexAppUITests {
    /// Runs last so the shared suite's scratch-hub pairing can be erased safely.
    func testZResetTrackexReturnsToWelcome() throws {
        executionTimeAllowance = 240
        let app = XCUIApplication()
        try launchPaired(app, location: "off")
        selectTab(app, "tab.settings", "Settings")

        let reset = app.buttons["settings.reset"]
        let settings = app.descendants(matching: .any)["settings.list"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        for _ in 0..<8 where !reset.isHittable { app.swipeUp() }
        XCTAssertTrue(reset.isHittable)

        reset.tap()
        let confirmation = app.alerts["Reset Trackex?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["Cancel"].tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(reset.isHittable)
        reset.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["Reset Trackex"].tap()

        let welcome = app.staticTexts["Welcome to Trackex"]
        let queued = app.alerts["Trackex reset"]
        XCTAssertTrue(welcome.waitForExistence(timeout: 25), "reset opens Welcome in the running app")
        if queued.exists { queued.buttons["OK"].tap() }
        XCTAssertTrue(app.buttons["onboarding.sample"].isHittable)
        XCTAssertFalse(tabButton(app, "tab.settings", "Settings").exists)

        app.terminate()
        app.launch()
        XCTAssertTrue(welcome.waitForExistence(timeout: 15), "a later launch still starts at Welcome")
    }
}
