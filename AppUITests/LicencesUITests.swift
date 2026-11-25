import XCTest

/// Settings > About > Licences (B5b): the intro card and three document rows, the component inventory with
/// search and the licence-family filter, a package page, and the About link rows.
extension TrackexAppUITests {
    /// Named to run after `testMapDaysSettingsAndDeletion` (tests run in name order): its `launchPaired` pairs
    /// the simulator, and the first-run walk there must start on an unpaired phone.
    @objc func testSettingsLicences() throws {
        let app = XCUIApplication()
        try launchPaired(app, location: "always")
        selectTab(app, "tab.settings", "Settings")
        for row in ["settings.privacy", "settings.support", "settings.sourceCode"] {
            let button = app.buttons[row]
            for _ in 0..<8 where !button.isHittable {
                app.swipeUp()
                sleep(1)
            }
            XCTAssertTrue(button.waitForExistence(timeout: 5), "About lists \(row)")
        }
        designShot(app, "design-settings-about")

        openSettingsRow(app, "settings.licences", title: "Licences")
        XCTAssertTrue(app.staticTexts["AGPL-3.0-only"].waitForExistence(timeout: 5), "the intro card names the licence")
        XCTAssertTrue(app.buttons["licences.sourceCode"].exists, "the intro card links the source code")
        designShot(app, "design-licences")

        app.buttons["licences.trackexLicence"].tap()
        XCTAssertTrue(app.navigationBars["Trackex licence"].waitForExistence(timeout: 10), "Trackex licence opens")
        let preamble = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "GNU AFFERO GENERAL PUBLIC LICENSE"))
        XCTAssertTrue(preamble.firstMatch.waitForExistence(timeout: 10), "the licence text loads")
        goBack(app, from: "Trackex licence")

        app.buttons["licences.components"].tap()
        let grdb = app.buttons["licences.component.GRDB.swift"]
        XCTAssertTrue(grdb.waitForExistence(timeout: 10), "the inventory lists GRDB.swift")
        XCTAssertTrue(app.buttons["licences.component.CoreGPX"].exists, "the inventory lists CoreGPX")
        designShot(app, "design-licences-components")

        let search = app.textFields["licences.search"]
        search.tap()
        search.typeText("zzz")
        XCTAssertTrue(app.descendants(matching: .any)["licences.noMatch"].waitForExistence(timeout: 5),
                      "a search with no match says so")
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 3))
        app.buttons["licences.filter.MIT"].tap()
        XCTAssertTrue(grdb.waitForExistence(timeout: 5), "the MIT filter keeps GRDB.swift")

        grdb.tap()
        XCTAssertTrue(app.buttons["licences.repository"].waitForExistence(timeout: 10), "the package page links its repository")
        let copyright = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Copyright"))
        XCTAssertTrue(copyright.firstMatch.exists, "the package page shows the package's own copyright")
        designShot(app, "design-licences-grdb")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(grdb.waitForExistence(timeout: 10), "Back returns to the inventory")
        XCTAssertTrue(app.buttons["licences.filter.MIT"].isSelected, "Back keeps the filter")
    }
}
