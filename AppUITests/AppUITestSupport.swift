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
        let screenshot = app.screenshot()
        guard let image = screenshot.image.cgImage else { return nil }
        let scale = CGFloat(image.width) / screenshot.image.size.width
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        let frame = window.frame
        let region = CGRect(x: frame.minX, y: frame.minY + 70, width: frame.width, height: frame.height - 70 - 120)
        let legend = app.descendants(matching: .any).matching(identifier: "map.speedLegend")
        let blocked = (app.buttons.allElementsBoundByIndex + legend.allElementsBoundByIndex)
            .filter(\.exists)
            .map(\.frame)
            .filter { !$0.isEmpty }
            .map {
                CGRect(x: $0.minX * scale, y: $0.minY * scale, width: $0.width * scale, height: $0.height * scale)
                    .insetBy(dx: -4, dy: -4)
            }
        var found: [(x: Int, y: Int)] = []
        let minX = max(0, Int(region.minX * scale)), maxX = min(width, Int(region.maxX * scale))
        let minY = max(0, Int(region.minY * scale)), maxY = min(height, Int(region.maxY * scale))
        for y in minY..<max(minY, maxY) {
            let row = blocked.filter { CGFloat(y) >= $0.minY && CGFloat(y) < $0.maxY }
            for x in minX..<max(minX, maxX) {
                if row.contains(where: { CGFloat(x) >= $0.minX && CGFloat(x) < $0.maxX }) { continue }
                let index = (y * width + x) * 4
                let red = Int(pixels[index]), green = Int(pixels[index + 1]), blue = Int(pixels[index + 2])
                let high = max(red, green, blue), low = min(red, green, blue)
                if high > 110, high - low > 60 { found.append((x, y)) }
            }
        }
        guard !found.isEmpty else { return nil }
        let meanX = found.reduce(0) { $0 + $1.x } / found.count
        let meanY = found.reduce(0) { $0 + $1.y } / found.count
        let nearest = found.min { lhs, rhs in
            (lhs.x - meanX) * (lhs.x - meanX) + (lhs.y - meanY) * (lhs.y - meanY)
                < (rhs.x - meanX) * (rhs.x - meanX) + (rhs.y - meanY) * (rhs.y - meanY)
        } ?? (meanX, meanY)
        return CGPoint(x: CGFloat(nearest.x) / scale, y: CGFloat(nearest.y) / scale)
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
