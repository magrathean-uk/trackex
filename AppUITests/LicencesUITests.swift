import XCTest

/// Settings > About > Licences (B5b): three plain text rows, the Trackex licence, the notices (the third-party
/// notices as headings, rows and licence texts), the component inventory and a package page, and the About link rows.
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
        try checkThirdPartyNotices(app, shots: "design-notices")
        goBack(app, from: "Notices and attribution")

        app.buttons["licences.components"].tap()
        let grdb = app.buttons["licences.component.GRDB.swift"]
        XCTAssertTrue(grdb.waitForExistence(timeout: 10), "the inventory lists GRDB.swift")
        XCTAssertTrue(app.buttons["licences.component.CoreGPX"].exists, "the inventory lists CoreGPX")
        designShot(app, "design-licences-components")

        grdb.tap()
        XCTAssertTrue(app.buttons["licences.repository"].waitForExistence(timeout: 10), "the package page links its repository")
        let copyright = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Copyright"))
        XCTAssertTrue(copyright.firstMatch.exists, "the package page shows the package's own copyright")
        designShot(app, "design-licences-grdb")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(grdb.waitForExistence(timeout: 10), "Back returns to the inventory")
    }

    /// The notices at the largest accessibility text size: the same headings, rows and licence texts, captured at
    /// the top, middle and end of the third-party notices. Runs after `testSettingsLicences` (name order).
    @objc func testSettingsLicencesNoticesAtLargestTextSize() throws {
        executionTimeAllowance = 300
        let app = XCUIApplication()
        try launchPaired(
            app, location: "always",
            extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        selectTab(app, "tab.settings", "Settings")
        openSettingsRow(app, "settings.licences", title: "Licences")
        let notices = app.buttons["licences.notices"]
        XCTAssertTrue(notices.waitForExistence(timeout: 10), "Licences lists the notices")
        notices.tap()
        XCTAssertTrue(app.navigationBars["Notices and attribution"].waitForExistence(timeout: 10), "the notices open")
        try checkThirdPartyNotices(app, shots: "design-notices-ax5")
        goBack(app, from: "Notices and attribution")
    }

    /// The third-party notices read as a page: a title, the Components heading over a plain row per package, and a
    /// "<Package> licence" heading over each licence text, with no markdown signs, generator line or text hash on
    /// screen. Takes design shots named `<shots>-top`, `-middle` and `-end`.
    private func checkThirdPartyNotices(_ app: XCUIApplication, shots: String) throws {
        let title = app.staticTexts["Third-party notices"]
        // The third-party notices are the last part, so a fling cannot pass them; at the largest text size NOTICE
        // alone runs to dozens of screens.
        for _ in 0..<40 where !title.exists {
            app.swipeUp()
        }
        XCTAssertTrue(title.exists, "the notices show the third-party notices under their title")
        for label in ["Components", "CoreGPX 0.9.4, MIT", "GRDB.swift 7.9.0, MIT", "CoreGPX licence", "GRDB.swift licence"] {
            XCTAssertTrue(app.staticTexts[label].exists, "the third-party notices show \(label)")
        }
        for (format, text) in [("label BEGINSWITH %@", "#"), ("label CONTAINS %@", "`"), ("label CONTAINS %@", "Generated by"),
                               ("label CONTAINS %@", "SHA-256"), ("label BEGINSWITH %@", "Text ")] {
            XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: format, text)).count, 0, "no text shows \(text)")
        }
        bringNearTop(app, title)
        designShot(app, "\(shots)-top")
        bringNearTop(app, app.staticTexts["CoreGPX licence"])
        designShot(app, "\(shots)-middle")
        let last = app.staticTexts["GRDB.swift licence"]
        for _ in 0..<20 {
            let before = last.frame
            app.swipeUp()
            sleep(1)
            if last.frame == before { break }
        }
        designShot(app, "\(shots)-end")
    }

    /// Drags the reader slowly, without momentum, until `element` sits in the top fifth of the screen.
    private func bringNearTop(_ app: XCUIApplication, _ element: XCUIElement) {
        let text = app.descendants(matching: .any)["licences.text"].firstMatch
        let height = app.windows.firstMatch.frame.height
        for _ in 0..<20 {
            let distance = element.frame.minY - height * 0.2
            if abs(distance) < height * 0.05 { break }
            let start = text.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: distance > 0 ? 0.8 : 0.3))
            let step = max(-height * 0.4, min(height * 0.4, distance))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -step)),
                        withVelocity: .slow, thenHoldForDuration: 0.3)
        }
    }
}
