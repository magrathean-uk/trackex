import XCTest

/// Shared UI-test helpers: pairing, tabs, the map, and the design screenshots.
extension TrackexAppUITests {
    /// The card says Stopped with the cause, and offers exactly one Fix with a 44 pt hit area.
    func expectStopCard(_ app: XCUIApplication, cause: String) {
        let label = app.descendants(matching: .any)["settings.stopCause"].firstMatch
        XCTAssertTrue(label.waitForExistence(timeout: 15), "the stop cause shows (\(cause))")
        let match = NSPredicate(format: "label CONTAINS %@", cause)
        let result = XCTWaiter().wait(for: [expectation(for: match, evaluatedWith: label)], timeout: 15)
        XCTAssertEqual(result, .completed, "the card names \(cause) (saw \(label.label))")
        XCTAssertEqual(app.buttons.matching(identifier: "settings.fix").count, 1, "one Fix button")
        XCTAssertGreaterThanOrEqual(app.buttons["settings.fix"].frame.height, minimumTargetSide, "Fix has a 44 pt hit area")
    }

    /// Fix brings iOS Settings to the foreground; the test takes no step inside Settings and returns.
    func expectFixOpensSettings(_ app: XCUIApplication) {
        app.buttons["settings.fix"].tap()
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 15), "Fix opens iOS Settings")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "trackex is back in front")
    }

    /// Taps a drawn route pixel, which opens one of the fitted days. The map fits the routes around the
    /// measured controls, so the old fixed 120 pt and 160 pt centre no longer lands on the line.
    func openDayFromRoute(_ app: XCUIApplication) {
        let map = app.descendants(matching: .any)["map.view"]
        XCTAssertTrue(map.waitForExistence(timeout: 30), "map view")
        let window = app.windows.firstMatch
        let point = routeTapPoint(app, map: map, window: window)
        XCTAssertNotNil(point, "a drawn route pixel to tap")
        guard let point else { return }
        window.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: point.x, dy: point.y))
            .tap()
    }

    /// A route pixel in the clear map area, away from the speed key and the tab bar.
    func routeTapPoint(_ app: XCUIApplication, map: XCUIElement, window: XCUIElement) -> CGPoint? {
        let legend = app.descendants(matching: .any).matching(identifier: "map.speedLegend")
        let blocked = (app.buttons.allElementsBoundByIndex + legend.allElementsBoundByIndex)
            .filter(\.exists)
            .map(\.frame)
            .filter { !$0.isEmpty }
        let scan = RoutePixelScanner.scan(
            app.screenshot(), region: RoutePixelScanner.mapRegion(of: window.frame), excluding: blocked)
        return scan.count > 0 ? scan.centre : nil
    }

    /// A keep-always PNG screenshot for the design review (DEC-027), taken once the screen has had a second
    /// to finish its transition; with TRACKEX_UI_SHOTS set, ui-test.sh exports it as `<name>.png`.
    func designShot(_ app: XCUIApplication, _ name: String) {
        sleep(1)
        let shot = XCTAttachment(data: app.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// Launches the app with Location set to `location` (the app's UI-test launch argument) and waits for
    /// the tab bar, pairing first when an earlier test has not.
    func launchPaired(_ app: XCUIApplication, location: String, extra: [String] = []) throws {
        // The literal must equal `LocationSetting.uiTestArgument` (App/iOS/Shell/Permissions.swift), which the app
        // reads; the UI test target cannot import app code.
        app.launchArguments = ["-trackexUITestLocation", location] + extra
        app.launch()
        if !waitForTab(app, "tab.map", "Map", timeout: 15) {
            let invite = try XCTUnwrap(
                ProcessInfo.processInfo.environment["TRACKEX_INVITE"], "TRACKEX_INVITE is not set; run tools/e2e/ui-test.sh")
            pairAndFinishOnboarding(app, invite: invite)
        }
        XCTAssertTrue(waitForTab(app, "tab.map", "Map", timeout: 30), "the tab bar shows (Location \(location))")
    }

    /// A tab bar button, by identifier where the system exposes it, otherwise by its title.
    func tabButton(_ app: XCUIApplication, _ identifier: String, _ title: String) -> XCUIElement {
        let byIdentifier = app.buttons[identifier]
        return byIdentifier.exists ? byIdentifier : app.tabBars.buttons[title]
    }

    func waitForTab(_ app: XCUIApplication, _ identifier: String, _ title: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if tabButton(app, identifier, title).exists { return true }
            usleep(500_000)
        }
        return false
    }

    func selectTab(_ app: XCUIApplication, _ identifier: String, _ title: String) {
        XCTAssertTrue(waitForTab(app, identifier, title, timeout: 15), "the \(title) tab shows")
        tabButton(app, identifier, title).tap()
    }

    func goBack(_ app: XCUIApplication, from title: String) {
        let bar = app.navigationBars[title]
        bar.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(bar.waitForNonExistence(timeout: 10), "back from \(title)")
    }

    /// Waits for the map's spoken state, e.g. "6 recorded days".
    func waitForMapValue(_ app: XCUIApplication, _ text: String, _ message: String) {
        let map = app.descendants(matching: .any)["map.view"]
        XCTAssertTrue(map.waitForExistence(timeout: 30), "map view: \(message)")
        let match = NSPredicate(format: "value BEGINSWITH %@", text)
        let result = XCTWaiter().wait(for: [expectation(for: match, evaluatedWith: map)], timeout: 45)
        XCTAssertEqual(result, .completed, "\(message) (saw \(map.value as? String ?? "nil"))")
    }
}
