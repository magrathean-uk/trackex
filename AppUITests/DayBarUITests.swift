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
}
