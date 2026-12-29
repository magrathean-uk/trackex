import XCTest

extension TrackexAppUITests {
    /// Runs last so the shared suite's scratch-hub pairing can be erased safely.
    func testZResetTrackexReturnsToWelcome() throws {
        executionTimeAllowance = 240
        let app = XCUIApplication()
        try launchPaired(app, location: "off")
        selectTab(app, "tab.settings", "Settings")
        addZoneBeforeReset(app)

        let reset = app.buttons["settings.reset"]
        let settings = app.descendants(matching: .any)["settings.list"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        for _ in 0..<8 where !reset.isHittable { app.swipeUp() }
        XCTAssertTrue(reset.isHittable)

        reset.tap()
        let confirmation = app.alerts["Reset Trackex?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        designShot(app, "reset-confirmation")
        confirmation.buttons["Cancel"].tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 5))
        XCTAssertTrue(reset.isHittable)
        reset.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["Reset Trackex"].tap()

        let welcome = app.staticTexts["Welcome to Trackex"]
        let queued = app.alerts["Trackex reset"]
        let failure = app.descendants(matching: .any)["reset.failure.codes"].firstMatch
        XCTAssertTrue(welcome.waitForExistence(timeout: 40) || failure.exists,
                      "reset opens Welcome in the running app")
        XCTAssertFalse(failure.exists, "reset failed: \(failure.exists ? failure.label : "")")
        if queued.exists { queued.buttons["OK"].tap() }
        designShot(app, "reset-welcome")
        XCTAssertTrue(app.buttons["onboarding.sample"].isHittable)
        XCTAssertFalse(tabButton(app, "tab.settings", "Settings").exists)

        app.terminate()
        app.launch()
        XCTAssertTrue(welcome.waitForExistence(timeout: 15), "a later launch still starts at Welcome")
    }

    /// A zone puts the synchronisable Keychain copy (DEC-055) in place, so the reset deletes a real item.
    private func addZoneBeforeReset(_ app: XCUIApplication) {
        openSettingsRow(app, "settings.zones", title: "Zones")
        let add = app.buttons["zones.addHere"]
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            .press(forDuration: 0.05, thenDragTo: app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.3)))
        let enabled = NSPredicate(format: "isEnabled == true")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: enabled, evaluatedWith: add)], timeout: 10), .completed)
        // The name the new zone gets (`ZoneEditorModel.defaultName`), absent until it is saved.
        let rows = app.buttons.matching(NSPredicate(format: "label MATCHES %@", "Zone [0-9]+, .*"))
        let name = "Zone \(rows.count + 1), "
        let saved = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        XCTAssertFalse(saved.exists, "no row for the zone before it is saved")
        add.tap()
        let save = app.buttons["zones.save"]
        let editor = app.descendants(matching: .any)["zones.editor"].firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        for _ in 0..<6 where !save.isHittable {
            editor.swipeUp()
            sleep(1)
        }
        save.tap()
        let offer = app.alerts["Delete or keep the points inside this zone?"]
        XCTAssertTrue(offer.waitForExistence(timeout: 10), "saving a new zone offers to remove the points inside it")
        offer.buttons["Keep Points"].tap()
        XCTAssertTrue(app.navigationBars["Zones"].waitForExistence(timeout: 10), "Save returns to the list")
        XCTAssertTrue(saved.waitForExistence(timeout: 10), "the zone is saved and listed before the reset")
        goBack(app, from: "Zones")
    }
}
