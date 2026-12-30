import XCTest

/// Settings > About > Licences (B5b): three plain text rows, the Trackex licence, the notices, the component
/// inventory and a package page, and the About link rows.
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
        XCTAssertTrue(app.buttons["licences.trackexLicence"].waitForExistence(timeout: 5), "Licences lists the Trackex licence")
        XCTAssertTrue(app.staticTexts["AGPL-3.0-only"].exists, "the Trackex licence row names the licence")
        XCTAssertTrue(app.buttons["licences.components"].exists, "Licences lists the components")
        XCTAssertTrue(app.buttons["licences.notices"].exists, "Licences lists the notices")
        // Each row ends in the navigation chevron; nothing else in the list is a picture or an icon.
        let pictures = app.scrollViews.firstMatch.descendants(matching: .image)
            .matching(NSPredicate(format: "identifier != %@", "chevron.forward"))
        XCTAssertEqual(pictures.count, 0, "the Licences list shows no pictures or icons beside the row chevrons")
        designShot(app, "design-licences")

        app.buttons["licences.trackexLicence"].tap()
        XCTAssertTrue(app.navigationBars["Trackex licence"].waitForExistence(timeout: 10), "Trackex licence opens")
        let preamble = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "GNU AFFERO GENERAL PUBLIC LICENSE"))
        XCTAssertTrue(preamble.firstMatch.waitForExistence(timeout: 10), "the licence text loads")
        designShot(app, "design-licences-trackex")
        goBack(app, from: "Trackex licence")

        app.buttons["licences.notices"].tap()
        XCTAssertTrue(app.navigationBars["Notices and attribution"].waitForExistence(timeout: 10), "the notices open")
        // NOTICE names the publisher in its copyright form, MAGRATHEAN UK LTD.
        let notice = app.staticTexts.containing(NSPredicate(format: "label CONTAINS[c] %@", "Magrathean UK Ltd"))
        XCTAssertTrue(notice.firstMatch.waitForExistence(timeout: 10), "the notices show NOTICE")
        // The text renders lazily: the third-party notices follow NOTICE further down.
        let thirdParty = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Trackex app third-party notices"))
        scrollLegalText(app, to: thirdParty.firstMatch)
        XCTAssertTrue(thirdParty.firstMatch.exists, "the notices show the third-party notices")
        goBack(app, from: "Notices and attribution")

        app.buttons["licences.components"].tap()
        let grdb = app.buttons["licences.component.GRDB.swift"]
        XCTAssertTrue(grdb.waitForExistence(timeout: 10), "the inventory lists GRDB.swift")
        XCTAssertTrue(app.buttons["licences.component.sentry-cocoa"].exists, "the inventory lists sentry-cocoa")
        designShot(app, "design-licences-components")

        grdb.tap()
        XCTAssertTrue(app.buttons["licences.repository"].waitForExistence(timeout: 10), "the package page links its repository")
        let copyright = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Copyright"))
        XCTAssertTrue(copyright.firstMatch.exists, "the package page shows the package's own copyright")
        designShot(app, "design-licences-grdb")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(grdb.waitForExistence(timeout: 10), "Back returns to the inventory")
    }

    /// NOTICE fills more than a screen and the reader is a lazy stack: scrolls down to `element` in half-screen
    /// drags without momentum, since a swipe flings past a block and drops it again.
    private func scrollLegalText(_ app: XCUIApplication, to element: XCUIElement) {
        let text = app.descendants(matching: .any)["licences.text"].firstMatch
        let lower = text.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
        let upper = text.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        for _ in 0..<12 {
            if element.waitForExistence(timeout: 1) { return }
            lower.press(forDuration: 0.05, thenDragTo: upper, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
    }
}
