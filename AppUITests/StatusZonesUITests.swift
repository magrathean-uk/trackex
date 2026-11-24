import XCTest

/// Status, its pages, and Zones, driven from the map (part of the main test).
extension TrackexAppUITests {
    /// The map is the root of one stack with no tab bar; the bar's Status cell opens Status in one tap. Status
    /// shows the four readings, reaches Upload details, Watch, Hub and (five taps on the build line)
    /// Diagnostics one level down, and its Zones and Import rows close it and push the feature on the map.
    func checkStatusNavigation(_ app: XCUIApplication) {
        XCTAssertEqual(app.tabBars.count, 0, "no tab bar")
        let headline = app.descendants(matching: .any)["sync.headline"]
        openStatus(app)
        for reading in ["status.waiting", "status.heldBack", "status.deletions", "status.lastUpload"] {
            XCTAssertTrue(app.descendants(matching: .any)[reading].exists, "Status shows \(reading)")
        }
        designShot(app, "design-status")

        openStatusPage(app, "status.upload", title: "Upload details")
        for row in ["Queue", "Last upload", "History", "Pending deletions"] {
            XCTAssertTrue(app.staticTexts[row].waitForExistence(timeout: 5), "Upload details keeps the \(row) row")
        }
        designShot(app, "design-status-upload")
        goBack(app, from: "Upload details")

        openStatusPage(app, "status.hub", title: "Hub")
        for row in ["Address", "Pairing"] {
            XCTAssertTrue(app.staticTexts[row].waitForExistence(timeout: 5), "Hub keeps the \(row) row")
        }
        XCTAssertTrue(app.buttons["settings.pairAgain"].exists, "Hub offers Pair again")
        designShot(app, "design-status-hub")
        goBack(app, from: "Hub")

        openStatusPage(app, "status.watch", title: "Watch")
        goBack(app, from: "Watch")

        let build = app.descendants(matching: .any)["status.build"]
        if !build.isHittable { app.swipeUp() }
        XCTAssertTrue(build.waitForExistence(timeout: 5), "Status shows the build line")
        for _ in 0..<5 { build.tap() }
        XCTAssertTrue(app.navigationBars["Diagnostics"].waitForExistence(timeout: 10), "five taps open Diagnostics")
        goBack(app, from: "Diagnostics")

        for (title, item) in [("Import", "importData")] {
            let row = app.buttons["map.menu.\(item)"]
            if !row.isHittable { app.swipeUp() }
            XCTAssertTrue(row.waitForExistence(timeout: 5), "Status lists \(title)")
            row.tap()
            XCTAssertTrue(headline.waitForNonExistence(timeout: 10), "\(title) closes Status")
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10), "Status opens \(title)")
            XCTAssertEqual(app.tabBars.count, 0, "no tab bar on \(title)")
            designShot(app, "design-import")
            goBackToMap(app, from: title)
            openStatus(app)
        }
        app.buttons["status.done"].tap()
        XCTAssertTrue(headline.waitForNonExistence(timeout: 10), "Done closes Status")
    }

    /// Zones from Status: empty, then a zone added at the cross (after moving the map), the list, the
    /// editor, and the zone deleted again so later tests see the map as seeded.
    func checkZones(_ app: XCUIApplication) {
        openStatus(app)
        let row = app.buttons["map.menu.zones"]
        if !row.isHittable { app.swipeUp() }
        row.tap()
        XCTAssertTrue(app.navigationBars["Zones"].waitForExistence(timeout: 10), "Status opens Zones")
        let add = app.buttons["zones.addHere"]
        XCTAssertTrue(add.waitForExistence(timeout: 10), "Zones offers Add zone here")
        XCTAssertGreaterThanOrEqual(add.frame.height, 44, "Add zone here has a 44 pt cell")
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
        let offer = app.alerts["Remove points inside this zone?"]
        XCTAssertTrue(offer.waitForExistence(timeout: 10), "saving a new zone offers to remove the points inside it")
        offer.buttons["Keep"].tap()
        XCTAssertTrue(app.navigationBars["Zones"].waitForExistence(timeout: 10), "Save returns to the list")
        let zoneRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Zone 1")).firstMatch
        XCTAssertTrue(zoneRow.waitForExistence(timeout: 10), "the list shows the new zone")
        designShot(app, "design-zones-list")
        zoneRow.tap()
        XCTAssertTrue(app.buttons["zones.delete"].waitForExistence(timeout: 10), "an existing zone can be deleted")
        designShot(app, "design-zones-edit")
        app.buttons["zones.delete"].tap()
        let confirm = app.buttons["Delete zone"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "deleting a zone asks first")
        confirm.tap()
        XCTAssertTrue(zoneRow.waitForNonExistence(timeout: 10), "the zone is gone")
        goBackToMap(app, from: "Zones")
    }

    func openStatus(_ app: XCUIApplication) {
        let menu = app.buttons["map.menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "Status cell on the map bar")
        XCTAssertEqual(menu.label, "Status")
        menu.tap()
        XCTAssertTrue(app.descendants(matching: .any)["sync.headline"].waitForExistence(timeout: 10), "one tap opens Status")
    }

    func openStatusPage(_ app: XCUIApplication, _ identifier: String, title: String) {
        let row = app.buttons[identifier]
        if !row.isHittable { app.swipeUp() }
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Status lists \(title)")
        row.tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10), "Status opens \(title)")
    }

    func goBack(_ app: XCUIApplication, from title: String) {
        let bar = app.navigationBars[title]
        bar.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(bar.waitForNonExistence(timeout: 10), "back from \(title)")
    }

    /// Opens Day details from the chart button.
    func openDayDetails(_ app: XCUIApplication) {
        let details = app.buttons["day.details"]
        XCTAssertTrue(details.waitForExistence(timeout: 10), "the chart button opens Day details")
        XCTAssertGreaterThanOrEqual(details.frame.width, 44)
        details.tap()
        let sheet = app.descendants(matching: .any).matching(identifier: "day.detailsSheet").firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "Day details opens")
    }
}
