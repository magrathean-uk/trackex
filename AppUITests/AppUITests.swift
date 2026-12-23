import XCTest

/// Drives the real app against a scratch hub that `tools/e2e/ui-test.sh` seeded with six days: one in
/// 2024 and five in 2025, of which three are in June 2025, the latest on 2025-06-16. Every day follows
/// one straight route, so a tap on a drawn route pixel opens one of them. The script passes the
/// hub's invitation line in `TRACKEX_INVITE` and checks afterwards that the hub no longer holds 2025-06-16.
/// The tests attach the build 13 design screenshots (DEC-027): Map healthy, badged and with the opaque bar;
/// Days populated and after a deletion; Day and Day details from Map and from Days; Settings recording,
/// stopped, stopped at AX5, its Upload details, Hub and Import; Zones; and the largest text size.
@MainActor
final class TrackexAppUITests: XCTestCase {
    /// The latest seeded day, 2025-06-16, as the day pill reads it.
    private let latestDayTitle = "Mon 16 Jun 2025"

    override func setUp() {
        continueAfterFailure = false
    }

    func testMapDaysSettingsAndDeletion() throws {
        // The design captures push this test past the 120 s default; ui-test.sh allows up to 300 s, all of it here.
        executionTimeAllowance = 300
        let env = ProcessInfo.processInfo.environment
        let invite = try XCTUnwrap(env["TRACKEX_INVITE"], "TRACKEX_INVITE is not set; run tools/e2e/ui-test.sh")

        let app = XCUIApplication()
        app.launch()
        pairAndFinishOnboarding(app, invite: invite, shots: true)

        // Map: the pure all-time map under the tab bar, no bar, strip or speed switch; the speed key bottom-left.
        selectTab(app, "tab.map", "Map")
        let map = app.descendants(matching: .any)["map.view"]
        XCTAssertTrue(map.waitForExistence(timeout: 30), "map view")
        waitForMapValue(app, "6 recorded days", "the map holds every seeded day")
        XCTAssertTrue(app.descendants(matching: .any)["map.speedLegend"].exists, "the on-map speed key")
        for retired in ["map.bar", "map.period", "map.menu", "map.speed", "map.stopBanner"] {
            XCTAssertFalse(app.descendants(matching: .any)[retired].exists, "\(retired) is retired")
        }
        designShot(app, "design-map")

        // A tapped route opens its Day on the Map stack, with the tab bar hidden; Back returns to the map.
        openDayFromRoute(app)
        let pill = app.staticTexts["day.pill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 15), "tapping the route opens its day")
        let summary = app.descendants(matching: .any).matching(identifier: "day.summary").firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 10), "the day's readings sit under the date")
        XCTAssertGreaterThanOrEqual(summary.frame.minY, pill.frame.maxY, "the readings are under the date")
        XCTAssertFalse(tabButton(app, "tab.days", "Days").isHittable, "the tab bar hides on a pushed Day")
        designShot(app, "design-day-from-map")
        openDayDetails(app)
        XCTAssertTrue(app.buttons["day.exportGPX"].waitForExistence(timeout: 5), "Day details offers Export GPX")
        // The sheet opens at medium, and Delete this day sits below the chart, so the list has to scroll
        // before that row is in the accessibility tree.
        let deleteFromMap = app.buttons["day.delete"]
        let detailsSheet = app.descendants(matching: .any).matching(identifier: "day.detailsSheet").firstMatch
        for _ in 0..<8 where !deleteFromMap.exists {
            detailsSheet.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.85))
                .press(forDuration: 0.05, thenDragTo: detailsSheet.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.25)))
            sleep(1)
        }
        XCTAssertTrue(deleteFromMap.waitForExistence(timeout: 5), "Day details offers Delete this day")
        designShot(app, "design-day-details-from-map")
        app.buttons["day.detailsDone"].tap()
        dayBack(app).tap()
        XCTAssertTrue(pill.waitForNonExistence(timeout: 10), "Back closes the day")
        XCTAssertTrue(map.waitForExistence(timeout: 10), "Back returns to the map")

        // Days: summary and month groups, newest first; the latest row opens the same Day.
        checkDaysAndDeleteLatest(app)

        // The map follows the deletion.
        selectTab(app, "tab.map", "Map")
        waitForMapValue(app, "5 recorded days", "the deleted day is gone from the map")

        checkSettingsNavigation(app)
        checkZones(app)
    }

    /// Days lists the seeded dates newest first under month headings with the summary above; the latest row
    /// opens its Day, whose details delete it; the hub's confirmation returns to Days without that row.
    private func checkDaysAndDeleteLatest(_ app: XCUIApplication) {
        selectTab(app, "tab.days", "Days")
        let list = app.descendants(matching: .any)["days.list"].firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 15), "Days shows its list")
        XCTAssertTrue(app.descendants(matching: .any)["days.summary"].firstMatch.waitForExistence(timeout: 30), "Days summary")
        XCTAssertTrue(app.staticTexts["June 2025"].waitForExistence(timeout: 10), "the June 2025 heading")
        let rows = app.buttons.matching(identifier: "days.row")
        let latest = rows.element(boundBy: 0)
        XCTAssertTrue(latest.waitForExistence(timeout: 15), "Days rows")
        XCTAssertTrue(latest.label.contains("16 June 2025"), "newest first (\(latest.label))")
        XCTAssertTrue(latest.label.contains("distance"), "the row reads its readings (\(latest.label))")
        designShot(app, "design-days")
        latest.tap()
        let pill = app.staticTexts["day.pill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 15), "a Days row opens its day")
        XCTAssertEqual(pill.label, latestDayTitle, "the day bar shows \(latestDayTitle)")
        designShot(app, "design-day")

        // Day details holds the readings, the chart, Export GPX and Delete this day. Deleting closes the
        // details, and the day view returns to Days once the hub confirms; ui-test.sh then asks the hub.
        openDayDetails(app)
        let delete = app.buttons["day.delete"]
        let screen = app.windows.firstMatch.frame
        // The drag runs in the sheet's own side margin (the screen padding inside its scroll view): on the speed
        // chart a drag reads the chart, and beside the sheet it pans the map. The first drag lifts the sheet to
        // its large detent, the next ones scroll it. Delete sits below the chart, so the row is not in the tree
        // until the list has scrolled.
        let sheet = app.descendants(matching: .any).matching(identifier: "day.detailsSheet").firstMatch
        for _ in 0..<8 where !delete.exists || !screen.contains(delete.frame) {
            sheet.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.85))
                .press(forDuration: 0.05, thenDragTo: sheet.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.25)))
            sleep(1)
        }
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "Day details offers Delete this day")
        XCTAssertTrue(screen.contains(delete.frame), "Delete this day is on screen")
        designShot(app, "design-day-details")
        delete.tap()
        let alert = app.alerts["Delete \(latestDayTitle)?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Delete"].tap()
        XCTAssertTrue(pill.waitForNonExistence(timeout: 45), "the day view closes after the hub confirms")
        XCTAssertTrue(list.waitForExistence(timeout: 10), "deletion returns to Days")
        let first = rows.element(boundBy: 0)
        let gone = NSPredicate(format: "label CONTAINS %@", "15 June 2025")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: gone, evaluatedWith: first)], timeout: 30), .completed,
                       "the deleted day is gone from Days (first row \(first.label))")
        designShot(app, "design-days-after-delete")
    }

    /// The app follows the device appearance (magra): with the simulator in light mode the launched app draws
    /// a light surface. The Map tab's cartography stays dark, so the check opens Settings first.
    func testAppFollowsALightSystemAppearance() throws {
        XCUIDevice.shared.appearance = .light
        defer { XCUIDevice.shared.appearance = .dark }
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
        let settings = app.tabBars.buttons["Settings"]
        if settings.waitForExistence(timeout: 10) { settings.tap() }
        sleep(2)
        let image = try XCTUnwrap(app.screenshot().image.cgImage)
        let data = try XCTUnwrap(image.dataProvider?.data as Data?)
        // A pixel near the left edge, mid-height: the grouped page ground.
        let bytes = image.bitsPerPixel / 8
        let offset = (image.height / 2) * image.bytesPerRow + 4 * bytes
        let luminance = (Int(data[offset]) + Int(data[offset + 1]) + Int(data[offset + 2])) / 3
        XCTAssertGreaterThan(luminance, 175, "surface is light in a light system (luminance \(luminance))")
    }

    /// At the largest accessibility text size: the remembered tab comes back on launch, the day bar keeps
    /// every control in its own 44 pt cell, Day details reaches every reading and action
    /// (`DayBarUITests.swift`), and Settings and Zones stay reachable. Runs after the deletion test
    /// (alphabetical order, which is also what leaves the app paired), so it opens 2025-06-15, the latest day
    /// left, and changes nothing.
    func testXDayBarAtLargestTextSize() throws {
        let app = XCUIApplication()
        try launchPaired(
            app, location: "always",
            extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        // The stop test ended on Settings: the tab survives the relaunch.
        XCTAssertTrue(
            app.descendants(matching: .any)["settings.list"].firstMatch.waitForExistence(timeout: 15),
            "the last chosen tab, Settings, comes back after relaunch")
        designShot(app, "design-settings-large-text")
        selectTab(app, "tab.days", "Days")
        designShot(app, "design-days-large-text")
        // Month rows are lazy: at this size they sit screens below the summary, so scroll down to them.
        let row = app.buttons.matching(identifier: "days.row").firstMatch
        let list = app.descendants(matching: .any)["days.list"].firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 30), "the Days list at the largest text size")
        var swipes = 0
        while !row.waitForExistence(timeout: swipes == 0 ? 15 : 2), swipes < 12 {
            list.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(row.exists, "Days rows at the largest text size")
        XCTAssertTrue(row.label.contains("15 June 2025"), "the latest day left is 2025-06-15 (\(row.label))")
        designShot(app, "design-days-large-text-rows")
        row.tap()
        checkDayBarAtLargestTextSize(app, title: "Sun 15 Jun 2025")
        dayBack(app).tap()
        // Scrolling down minimised the tab bar: scroll back up until the Settings tab shows again.
        var back = 0
        while !waitForTab(app, "tab.settings", "Settings", timeout: 2), back < 12 {
            list.swipeDown()
            back += 1
        }
        checkZonesAtLargestTextSize(app)
    }

    /// A Location stop badges Settings once and nowhere else: the Settings tab reads "Tracking stopped", the
    /// tracking card names the cause with one plain Fix, and Fix opens iOS Settings. Always and precise
    /// recovers: no badge, "Recording". Each launch sets the Location setting through the app's UI-test launch
    /// argument, so the test never drives iOS Settings.
    func testStopBadgeForEachLocationSetting() throws {
        let app = XCUIApplication()
        for (state, cause) in [
            ("whileUsing", "Location is set to While Using"), ("off", "Location is off"),
            ("preciseOff", "Precise location is off")
        ] {
            try launchPaired(app, location: state)
            selectTab(app, "tab.map", "Map")
            let settingsTab = tabButton(app, "tab.settings", "Settings")
            // How the system exposes a tab badge is not ours to fix: report a miss without stopping the test.
            continueAfterFailure = true
            defer { continueAfterFailure = false }
            XCTAssertTrue((settingsTab.value as? String ?? "").contains("Tracking stopped") || settingsTab.label.contains("1"),
                          "the Settings tab is badged (\(settingsTab.label), \(settingsTab.value as? String ?? ""))")
            if state == "off" { designShot(app, "design-map-stopped") }
            selectTab(app, "tab.settings", "Settings")
            expectStopCard(app, cause: cause)
            if state == "off" {
                designShot(app, "design-settings-stopped")
                expectFixOpensSettings(app)
            }
        }
        // Stopped at the largest text size: Fix on its own line, the rows reachable by scrolling.
        try launchPaired(
            app, location: "off",
            extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        selectTab(app, "tab.settings", "Settings")
        expectStopCard(app, cause: "Location is off")
        designShot(app, "design-settings-stopped-large-text")
        app.swipeUp()
        designShot(app, "design-settings-stopped-large-text-rows")

        // Recovery: Always and precise. The literal equals `TrackexReduceTransparencyOverride.uiTestArgument`.
        try launchPaired(app, location: "always", extra: ["-trackexUITestReduceTransparency"])
        selectTab(app, "tab.map", "Map")
        designShot(app, "design-map-reduce-transparency")
        selectTab(app, "tab.settings", "Settings")
        let card = app.descendants(matching: .any)["settings.header"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10), "the tracking card")
        XCTAssertFalse(app.buttons["settings.fix"].exists, "no Fix while tracking runs")
        XCTAssertFalse(app.descendants(matching: .any)["settings.stopCause"].exists, "no stop cause while tracking runs")
        designShot(app, "design-settings-recording")
    }

    // MARK: Helpers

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
    private func expectFixOpensSettings(_ app: XCUIApplication) {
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
    private func routeTapPoint(_ app: XCUIApplication, map: XCUIElement, window: XCUIElement) -> CGPoint? {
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
