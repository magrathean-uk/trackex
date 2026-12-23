import XCTest

/// Settings, its pages, and Zones, driven from the Settings tab (part of the main test).
extension TrackexAppUITests {
    /// Settings shows the tracking card, the four upload readings and every group; it reaches Upload details,
    /// Hub, Watch, Import and (five taps on Build) Diagnostics one level down on its own stack. Units and About
    /// the map are gone, and the Upload details row keeps its short value on one line.
    func checkSettingsNavigation(_ app: XCUIApplication) {
        selectTab(app, "tab.settings", "Settings")
        XCTAssertTrue(app.descendants(matching: .any)["settings.header"].firstMatch.waitForExistence(timeout: 10),
                      "Settings opens on the tracking card")
        XCTAssertTrue(app.descendants(matching: .any)["settings.upload"].exists, "Settings shows Upload details")
        // N7: the counters live in the Upload details row, not in rows of their own.
        for folded in ["settings.waiting", "settings.heldBack", "settings.deletions", "settings.lastUpload"] {
            XCTAssertFalse(app.descendants(matching: .any)[folded].exists, "Settings no longer has \(folded)")
        }
        designShot(app, "design-settings")
        for retired in ["settings.units", "settings.aboutMap"] {
            XCTAssertFalse(app.descendants(matching: .any)[retired].exists, "Settings no longer has \(retired)")
        }
        let upload = app.buttons["settings.upload"]
        XCTAssertTrue(upload.waitForExistence(timeout: 5), "Settings lists Upload details")
        // One line is the 52 pt minimum row; a wrapped or stacked value would make it taller.
        XCTAssertLessThanOrEqual(upload.frame.height, 56, "the Upload details value fits on the row's one line")

        openSettingsRow(app, "settings.upload", title: "Upload details")
        for row in ["From Apple Watch", "On this iPhone", "Deletions waiting", "Last upload", "History"] {
            XCTAssertTrue(app.staticTexts[row].waitForExistence(timeout: 5), "Upload details keeps the \(row) row")
        }
        designShot(app, "design-settings-upload")
        goBack(app, from: "Upload details")

        openSettingsRow(app, "settings.hub", title: "Hub")
        for row in ["Address", "Pairing"] {
            XCTAssertTrue(app.staticTexts[row].waitForExistence(timeout: 5), "Hub keeps the \(row) row")
        }
        XCTAssertTrue(app.buttons["settings.pairAgain"].exists, "Hub offers Pair again")
        designShot(app, "design-settings-hub")
        goBack(app, from: "Hub")

        openSettingsRow(app, "settings.watch", title: "Watch")
        goBack(app, from: "Watch")

        openSettingsRow(app, "settings.importGPX", title: "Import")
        designShot(app, "design-import")
        goBack(app, from: "Import")

        let build = app.descendants(matching: .any)["settings.build"]
        for _ in 0..<6 where !build.isHittable {
            app.swipeUp()
            sleep(1)
        }
        XCTAssertTrue(build.waitForExistence(timeout: 5), "Settings shows the build row")
        for _ in 0..<5 { build.tap() }
        XCTAssertTrue(app.navigationBars["Diagnostics"].waitForExistence(timeout: 10), "five taps open Diagnostics")
        goBack(app, from: "Diagnostics")
    }

    /// Zones from Settings: empty, then a zone added at the cross (after moving the map), the list, the
    /// editor, and the zone deleted again so later tests see the map as seeded.
    func checkZones(_ app: XCUIApplication) {
        openSettingsRow(app, "settings.zones", title: "Zones")
        let add = app.buttons["zones.addHere"]
        XCTAssertTrue(add.waitForExistence(timeout: 10), "Zones offers Add zone here")
        XCTAssertGreaterThanOrEqual(add.frame.height, minimumTargetSide, "Add zone here has a 44 pt cell")
        designShot(app, "design-zones")
        // Moving the map gives "Add zone here" a real place.
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            .press(forDuration: 0.05, thenDragTo: app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.35)))
        let enabled = NSPredicate(format: "isEnabled == true")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: enabled, evaluatedWith: add)], timeout: 10), .completed,
                       "a moved map enables Add zone here")
        add.tap()
        XCTAssertTrue(app.navigationBars["Zone"].waitForExistence(timeout: 10), "Add zone here opens the editor")
        XCTAssertTrue(app.descendants(matching: .any)["zoneRadiusSlider"].exists, "the editor has the radius slider")
        XCTAssertFalse(add.exists, "the add control hides while editing")
        app.buttons["zones.save"].tap()
        let offer = app.alerts["Delete or keep the points inside this zone?"]
        XCTAssertTrue(offer.waitForExistence(timeout: 10), "saving a new zone offers to remove the points inside it")
        offer.buttons["Keep Points"].tap()
        XCTAssertTrue(app.navigationBars["Zones"].waitForExistence(timeout: 10), "Save returns to the list")
        let zoneRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Zone 1")).firstMatch
        XCTAssertTrue(zoneRow.waitForExistence(timeout: 10), "the list shows the new zone")
        designShot(app, "design-zones-list")
        zoneRow.tap()
        XCTAssertTrue(app.buttons["zones.delete"].waitForExistence(timeout: 10), "an existing zone can be deleted")
        designShot(app, "design-zones-edit")
        app.buttons["zones.delete"].tap()
        // The editor's own button (N4) shares the title, so the confirmation's is the one without its identifier.
        let confirm = app.buttons.matching(
            NSPredicate(format: "label == %@ AND identifier != %@", "Delete Zone", "zones.delete")).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "deleting a zone asks first")
        confirm.tap()
        XCTAssertTrue(zoneRow.waitForNonExistence(timeout: 10), "the zone is gone")
        goBack(app, from: "Zones")
    }

    /// Scrolls Settings until the row is reachable, opens it and waits for its title.
    /// Search downward first. After Diagnostics the list sits at the build row, so a row nearer the top
    /// is found by scrolling back up.
    func openSettingsRow(_ app: XCUIApplication, _ identifier: String, title: String) {
        let row = app.buttons[identifier]
        for _ in 0..<8 where !row.isHittable {
            app.swipeUp()
            sleep(1)
        }
        for _ in 0..<8 where !row.isHittable {
            app.swipeDown()
            sleep(1)
        }
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Settings lists \(title)")
        row.tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10), "Settings opens \(title)")
    }

    /// Opens Day details from the chart button.
    func openDayDetails(_ app: XCUIApplication) {
        let details = app.buttons["day.details"]
        XCTAssertTrue(details.waitForExistence(timeout: 10), "the chart button opens Day details")
        XCTAssertTrue(details.isHittable, "the chart button is hittable")
        details.tap()
        let sheet = app.descendants(matching: .any).matching(identifier: "day.detailsSheet").firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "Day details opens")
    }
}
