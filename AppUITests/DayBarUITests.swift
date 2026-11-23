import XCTest

/// The compact bars at the largest accessibility text size (replaces the day strip checks).
extension TrackexAppUITests {
    /// The map bar gives the period and its count the first row and the steps and Status their own 44 pt
    /// cells on the second; nothing is truncated.
    func checkMapBarAtLargestTextSize(_ app: XCUIApplication) {
        // The period is a button: it opens the time strip.
        let period = app.descendants(matching: .any)["map.period"].firstMatch
        let count = app.staticTexts["map.dayCount"]
        XCTAssertTrue(period.waitForExistence(timeout: 10), "the period shows")
        XCTAssertFalse(period.label.contains("\u{2026}") || count.label.contains("\u{2026}"), "nothing is truncated")
        let status = app.buttons["map.menu"]
        for control in [app.buttons["map.previous"], app.buttons["map.next"], status] {
            XCTAssertTrue(control.exists, "\(control.identifier) shows")
            XCTAssertGreaterThanOrEqual(control.frame.width, 44, "\(control.identifier) is at least 44 pt wide")
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, "\(control.identifier) is at least 44 pt tall")
        }
        XCTAssertGreaterThanOrEqual(status.frame.minY, count.frame.maxY - 1, "Status sits on the row under the period")
        designShot(app, "design-map-large-text")
    }

    /// The day bar wraps the date in full, keeps Back and the day steps in 44 pt cells, and lists the three
    /// readings; Day details opens large and reaches all four readings, Export GPX and Delete this day.
    func checkDayBarAtLargestTextSize(_ app: XCUIApplication, title: String) {
        let date = app.staticTexts["day.pill"]
        XCTAssertTrue(date.waitForExistence(timeout: 15), "tapping the route opens its day")
        XCTAssertEqual(date.label, title, "the day bar shows the date")
        for identifier in ["day.back", "day.previous", "day.next"] {
            let button = app.buttons[identifier]
            XCTAssertTrue(button.exists, "\(identifier) shows")
            XCTAssertGreaterThanOrEqual(button.frame.height, 44, "\(identifier) is at least 44 pt tall")
            XCTAssertGreaterThanOrEqual(button.frame.width, 44, "\(identifier) is at least 44 pt wide")
        }
        let screen = app.windows.firstMatch.frame
        for reading in ["Distance", "Duration", "Max speed"] {
            let element = app.staticTexts.matching(NSPredicate(format: "label == %@", reading)).firstMatch
            XCTAssertTrue(element.waitForExistence(timeout: 5), "the bar reads \(reading)")
            XCTAssertTrue(screen.contains(element.frame), "\(reading) is on screen")
        }
        designShot(app, "design-day-large-text")

        openDayDetails(app)
        for figure in ["Distance", "Duration", "Max speed", "Mean speed"] {
            let sheet = app.descendants(matching: .any).matching(identifier: "day.detailsSheet").firstMatch
            let element = sheet.descendants(matching: .any).matching(NSPredicate(format: "label == %@", figure)).firstMatch
            XCTAssertTrue(element.waitForExistence(timeout: 5), "\(figure) shows in Day details")
        }
        designShot(app, "design-day-details-large-text")
        let delete = app.buttons["day.delete"]
        for _ in 0..<6 where !screen.contains(delete.frame) {
            app.swipeUp()
            sleep(1)
        }
        XCTAssertTrue(screen.contains(delete.frame), "Delete this day is reachable at the largest text size")
        XCTAssertTrue(app.buttons["day.exportGPX"].exists, "Export GPX is reachable at the largest text size")
        XCTAssertGreaterThanOrEqual(delete.frame.height, 44, "Delete this day is a 44 pt row")
        designShot(app, "design-day-details-large-text-actions")
        app.buttons["day.detailsDone"].tap()
        let sheet = app.descendants(matching: .any).matching(identifier: "day.detailsSheet").firstMatch
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10), "Done closes Day details")
    }

    /// Zones at the largest text size: the panel takes at most half the height under the bar, and Add zone
    /// here stays fully between the bar and the panel; the editor's Cancel is reachable inside the panel.
    func checkZonesAtLargestTextSize(_ app: XCUIApplication) {
        openStatus(app)
        let row = app.buttons["map.menu.zones"]
        for _ in 0..<6 where !row.isHittable {
            app.swipeUp()
            sleep(1)
        }
        row.tap()
        let bar = app.navigationBars["Zones"]
        XCTAssertTrue(bar.waitForExistence(timeout: 10), "Status opens Zones at the largest text size")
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
        goBackToMap(app, from: "Zones")
    }
}
