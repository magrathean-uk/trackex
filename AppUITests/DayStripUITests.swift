import XCTest

extension TrackexAppUITests {
    /// Opens the expanded strip at the largest text size: every figure shows inside the screen, the strip
    /// stays under the top chrome (it scrolls instead of growing), and MapKit's attribution, which the map
    /// lifts above the strip, is not covered by it.
    func checkExpandedStripAtLargestTextSize(_ app: XCUIApplication) {
        let strip = app.descendants(matching: .any).matching(identifier: "day.strip").firstMatch
        XCTAssertTrue(strip.waitForExistence(timeout: 5), "the day strip shows")
        strip.tap()  // the figures expand the strip
        let screen = app.windows.firstMatch.frame
        for figure in ["Distance", "Duration", "Max speed", "Mean speed"] {
            let label = app.staticTexts[figure]
            XCTAssertTrue(label.waitForExistence(timeout: 5), "\(figure) shows in the expanded strip")
            XCTAssertTrue(screen.contains(label.frame), "\(figure) is inside the screen at the largest text size")
        }
        designShot(app, "design-day-strip-large-text")
        let pill = app.descendants(matching: .any).matching(identifier: "day.pill").firstMatch
        let stripFrame = app.descendants(matching: .any).matching(identifier: "day.strip").firstMatch.frame
        XCTAssertGreaterThanOrEqual(stripFrame.minY, pill.frame.maxY, "the strip stays under the day pill")
        let attribution = app.links["Legal"]
        XCTAssertTrue(attribution.waitForExistence(timeout: 5), "MapKit's Legal link is on the day map")
        XCTAssertLessThanOrEqual(attribution.frame.maxY, stripFrame.minY + 1, "the strip does not cover the map's attribution")
    }
}
