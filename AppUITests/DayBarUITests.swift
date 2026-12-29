import XCTest

/// 44 pt less layout rounding: a cell placed at a fractional offset measures 43.99999 pt.
let minimumTargetSide: CGFloat = 44 - 0.01

/// The system Back of a pushed Day (N1): the navigation bar's leading button.
@MainActor
func dayBack(_ app: XCUIApplication) -> XCUIElement {
    app.navigationBars.firstMatch.buttons.element(boundBy: 0)
}

/// The day bar, Day details and Zones at the largest accessibility text size.
extension TrackexAppUITests {
    /// The navigation bar shows the date in full and at least the distance under it, the bottom toolbar keeps the
    /// day steps; Day details opens large and reaches all four readings, Export GPX and Delete this
    /// day.
    func checkDayBarAtLargestTextSize(_ app: XCUIApplication, title: String) {
        let date = app.staticTexts["day.pill"]
        XCTAssertTrue(date.waitForExistence(timeout: 15), "tapping the route opens its day")
        XCTAssertEqual(date.label, title, "the navigation bar shows the date")
        XCTAssertTrue(dayBack(app).exists, "the system Back shows")
        for identifier in ["day.previous", "day.next"] {
            let button = app.buttons[identifier]
            XCTAssertTrue(button.exists, "\(identifier) shows")
            XCTAssertTrue(button.isHittable, "\(identifier) is hittable")
        }
        let screen = app.windows.firstMatch.frame
        // The bar's subtitle drops whole readings where the line does not fit; Day details has all of them.
        let distance = app.staticTexts.matching(NSPredicate(format: "label == %@", "Distance")).firstMatch
        XCTAssertTrue(distance.waitForExistence(timeout: 5), "the bar reads Distance")
        XCTAssertTrue(screen.contains(distance.frame), "Distance is on screen")
        designShot(app, "design-day-large-text")

        openDayDetails(app)
        let details = app.descendants(matching: .any).matching(identifier: "day.detailsSheet").firstMatch
        let dragSheetUp = {
            details.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.85))
                .press(forDuration: 0.05, thenDragTo: details.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.25)))
            sleep(1)
        }
        // Export GPX sits above the readings. The list is lazy and drops its row once it has scrolled far past,
        // so it is checked here, before any scrolling towards the readings and Delete this day.
        let export = app.buttons["day.exportGPX"]
        _ = export.waitForExistence(timeout: 5)
        for _ in 0..<6 where !export.exists || !export.isHittable { dragSheetUp() }
        XCTAssertTrue(export.exists && export.isHittable, "Export GPX is reachable at the largest text size")
        for figure in ["Distance", "Duration", "Max speed", "Mean speed"] {
            let element = details.descendants(matching: .any).matching(NSPredicate(format: "label == %@", figure)).firstMatch
            // At the largest text size the readings are taller than the sheet, and the list is lazy, so a
            // reading below the fold is not in the tree until the sheet scrolls.
            for _ in 0..<6 where !element.exists { dragSheetUp() }
            XCTAssertTrue(element.waitForExistence(timeout: 5), "\(figure) shows in Day details")
        }
        designShot(app, "design-day-details-large-text")
        let delete = app.buttons["day.delete"]
        // B4 put the five speed bands above the actions, so at this size they sit several screens down. The
        // swipe starts in the leading margin beside the cards: on the speed chart a drag reads the chart, not
        // scrolls, and the trailing edge is the scroll indicator's lane, where a held press grabs the indicator
        // and the drag scrubs the sheet back towards its top.
        let window = app.windows.firstMatch
        for _ in 0..<14 where !delete.exists || !screen.contains(delete.frame) {
            window.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.8))
                .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.3)))
            sleep(1)
        }
        XCTAssertTrue(screen.contains(delete.frame), "Delete this day is reachable at the largest text size")
        XCTAssertTrue(delete.isHittable, "Delete this day is hittable at the largest text size")
        XCTAssertGreaterThanOrEqual(delete.frame.height, minimumTargetSide, "Delete this day is a 44 pt row")
        designShot(app, "design-day-details-large-text-actions")
        app.buttons["day.detailsDone"].tap()
        let sheet = app.descendants(matching: .any).matching(identifier: "day.detailsSheet").firstMatch
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10), "Done closes Day details")
    }

    /// Zones at the largest text size: the panel takes at most half the height under the bar, and Add zone
    /// here stays fully between the bar and the panel; the editor's Cancel is reachable inside the panel.
    func checkZonesAtLargestTextSize(_ app: XCUIApplication) {
        selectTab(app, "tab.settings", "Settings")
        openSettingsRow(app, "settings.zones", title: "Zones")
        let bar = app.navigationBars["Zones"]
        let add = app.buttons["zones.addHere"]
        let panel = app.descendants(matching: .any)["zones.panel"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 10) && panel.exists, "Zones shows its panel and Add zone here")
        let window = app.windows.firstMatch.frame
        XCTAssertLessThanOrEqual(panel.frame.height, (window.maxY - bar.frame.maxY) / 2 + 1,
                                 "the panel leaves the map at least half the height under the bar")
        XCTAssertGreaterThanOrEqual(add.frame.minY, bar.frame.maxY, "Add zone here is not behind the bar")
        XCTAssertLessThanOrEqual(add.frame.maxY, panel.frame.minY + 1, "Add zone here is above the panel")
        designShot(app, "design-zones-large-text")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            .press(forDuration: 0.05, thenDragTo: app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.3)))
        let enabled = NSPredicate(format: "isEnabled == true")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: enabled, evaluatedWith: add)], timeout: 10), .completed,
                       "a moved map enables Add zone here")
        add.tap()
        XCTAssertTrue(app.navigationBars["Zone"].waitForExistence(timeout: 10), "Add zone here opens the editor")
        designShot(app, "design-zones-edit-large-text")
        let cancel = app.buttons["zones.cancel"]
        let editor = app.descendants(matching: .any)["zones.editor"].firstMatch
        for _ in 0..<6 where !cancel.isHittable {
            editor.swipeUp()
            sleep(1)
        }
        XCTAssertTrue(cancel.isHittable, "the editor's actions scroll into reach inside the panel")
        cancel.tap()
        XCTAssertTrue(bar.waitForExistence(timeout: 10), "Cancel returns to the list")
        goBack(app, from: "Zones")
    }
}
