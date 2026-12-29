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

    /// The app follows the device appearance (magra): with the simulator in light mode the paired app draws a
    /// light Settings surface. The Map tab's cartography stays dark, so the check is made on Settings. Named to
    /// run after the tests that need the unpaired phone (the invitation pairs it once).
    func testSettingsFollowsALightSystemAppearance() throws {
        let appearance = XCUIDevice.shared.appearance
        XCUIDevice.shared.appearance = .light
        defer { XCUIDevice.shared.appearance = appearance == .unspecified ? .dark : appearance }
        let app = XCUIApplication()
        try launchPaired(app, location: "always")
        selectTab(app, "tab.settings", "Settings")
        XCTAssertTrue(app.descendants(matching: .any)["settings.list"].firstMatch.waitForExistence(timeout: 15),
                      "Settings shows its list")
        sleep(2)
        let image = try XCTUnwrap(app.screenshot().image.cgImage)
        let bitmap = try XCTUnwrap(PixelBitmap(image))
        // A pixel near the left edge, mid-height: the grouped page ground.
        let ground = bitmap.rgb(x: 4, y: bitmap.height / 2)
        let luminance = (ground.red + ground.green + ground.blue) / 3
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
}
