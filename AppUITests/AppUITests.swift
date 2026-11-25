import XCTest

/// Drives the real app against a scratch hub that `tools/e2e/ui-test.sh` seeded with six days: one in
/// 2024 and five in 2025, of which three are in June 2025, the latest on 2025-06-16. Every day follows
/// one straight route, so a tap at the centre of the fitted map lands on one of them. The script passes the
/// hub's invitation line in `TRACKEX_INVITE` and checks afterwards that the hub no longer holds 2025-06-16.
/// The tests attach the build 13 design screenshots (DEC-027): Map healthy, badged and with the opaque bar;
/// Days populated and after a deletion; Day and Day details from Map and from Days; Settings recording,
/// stopped, stopped at AX5, its Upload details, Hub, About the map and Import; Zones; and the largest text size.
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

        // Map: the pure all-time map under the tab bar, no bar, strip, legend or speed switch.
        selectTab(app, "tab.map", "Map")
        let map = app.descendants(matching: .any)["map.view"]
        XCTAssertTrue(map.waitForExistence(timeout: 30), "map view")
        waitForMapValue(app, "6 recorded days", "the map holds every seeded day")
        for retired in ["map.bar", "map.period", "map.menu", "map.speed", "map.speedLegend", "map.stopBanner"] {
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
        XCTAssertTrue(app.buttons["day.delete"].waitForExistence(timeout: 5), "Day details offers Delete this day")
        designShot(app, "design-day-details-from-map")
        app.buttons["day.detailsDone"].tap()
        app.buttons["day.back"].tap()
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
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "Day details offers Delete this day")
        let screen = app.windows.firstMatch.frame
        for _ in 0..<6 where !screen.contains(delete.frame) {
            app.swipeUp()
            sleep(1)
        }
        XCTAssertTrue(screen.contains(delete.frame), "Delete this day is on screen")
        designShot(app, "design-day-details")
        delete.tap()
        let alert = app.alerts["Delete this day?"]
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

    /// The app is dark only: with the simulator in light mode the launched app still draws a dark surface.
    func testAppStaysDarkWhenSystemIsLight() throws {
        XCUIDevice.shared.appearance = .light
        defer { XCUIDevice.shared.appearance = .dark }
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30))
        sleep(2)
        let image = try XCTUnwrap(app.screenshot().image.cgImage)
        let data = try XCTUnwrap(image.dataProvider?.data as Data?)
        // A pixel near the left edge, mid-height: the app surface.
        let bytes = image.bitsPerPixel / 8
        let offset = (image.height / 2) * image.bytesPerRow + 4 * bytes
        let luminance = (Int(data[offset]) + Int(data[offset + 1]) + Int(data[offset + 2])) / 3
        XCTAssertLessThan(luminance, 80, "surface is dark in a light system (luminance \(luminance))")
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
        app.buttons["day.back"].tap()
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

        // Recovery: Always and precise. The literal equals `TTReduceTransparencyOverride.uiTestArgument`.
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
        XCTAssertGreaterThanOrEqual(app.buttons["settings.fix"].frame.height, 44, "Fix has a 44 pt hit area")
    }

    /// Fix brings iOS Settings to the foreground; the test takes no step inside Settings and returns.
    private func expectFixOpensSettings(_ app: XCUIApplication) {
        app.buttons["settings.fix"].tap()
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 15), "Fix opens iOS Settings")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "trackex is back in front")
    }

    /// Taps the fitted all-time routes, which opens one of their days.
    func openDayFromRoute(_ app: XCUIApplication) {
        let map = app.descendants(matching: .any)["map.view"]
        let frame = map.frame
        // The map fits the routes into the area between a 120 pt top and 160 pt bottom inset.
        let dy = (120 + (frame.height - 160)) / 2 / frame.height
        map.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy)).tap()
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

// MARK: First run

extension TrackexAppUITests {
    /// Walks the eight first-run pages by the page shown ("Step N of 8" on `onboarding.progress`) and the pinned
    /// actions (`onboarding.primary`, `onboarding.secondary`): Tracking is passed with "Continue anyway", so
    /// Location is never asked and the tracking engine stays idle; Connect pairs by pasting the invitation into
    /// `onboarding.invitation`; page 7 settles the zones (the fixture has none to restore) and skips Health;
    /// page 8 allows the stop alert. Ends on the tab bar. With `shots`, the first page and Connect are attached
    /// as design screenshots.
    fileprivate func pairAndFinishOnboarding(_ app: XCUIApplication, invite: String, shots: Bool = false) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let progress = app.descendants(matching: .any)["onboarding.progress"].firstMatch
        let deadline = Date().addingTimeInterval(120)
        var typed = false
        var onboardingShot = !shots
        var seen: Set<Int> = []
        while Date() < deadline, !tabButton(app, "tab.map", "Map").exists {
            let alert = springboard.alerts.firstMatch
            if alert.exists {
                // Only the stop alert is asked here; allow it.
                let allow = alert.buttons["Allow"]
                (allow.exists ? allow : alert.buttons.element(boundBy: 0)).tap()
            } else if progress.exists, let step = Self.step(progress.label) {
                if !onboardingShot {
                    designShot(app, "design-onboarding")
                    onboardingShot = true
                }
                seen.insert(step)
                takeOnboardingStep(app, step: step, invite: invite, typed: &typed, shots: shots)
            }
            usleep(500_000)
        }
        XCTAssertTrue(waitForTab(app, "tab.map", "Map", timeout: 10), "first run ends on the Map tab")
        XCTAssertTrue(typed, "Connect paired by pasting the invitation")
        XCTAssertTrue(seen.isSuperset(of: [1, 2, 3, 4, 5, 6, 8]), "every page was shown (\(seen.sorted()))")
    }

    /// One move on page `step`.
    private func takeOnboardingStep(_ app: XCUIApplication, step: Int, invite: String, typed: inout Bool, shots: Bool) {
        let primary = app.buttons["onboarding.primary"]
        let secondary = app.buttons["onboarding.secondary"]
        switch step {
        case 1:
            // Welcome offers sample data beside "Get started" (App Review needs a way in without a hub).
            XCTAssertTrue(app.buttons["onboarding.sample"].exists, "Welcome offers Try with sample data")
            if primary.exists, primary.isEnabled { primary.tap() }
        case 2:
            // "Continue anyway": the system Location prompt never shows.
            if secondary.exists { secondary.tap() }
        case 5 where !typed:
            typed = pasteInvitation(app, invite: invite, shots: shots)
        case 7:
            // A fresh install waits for its zones (DEC-062); the fixture has none to restore. Then "Skip for now":
            // no Health import in the UI test.
            let noZones = app.buttons["zones.restoring.none"]
            if noZones.exists {
                noZones.tap()
            } else if secondary.exists {
                secondary.tap()
            }
        default:
            if primary.exists, primary.isEnabled { primary.tap() }
        }
    }

    /// Connect: types the invitation into `onboarding.invitation`, revealing it with `onboarding.connect.paste`
    /// first where the page hides it behind the scanner. True once typed.
    private func pasteInvitation(_ app: XCUIApplication, invite: String, shots: Bool) -> Bool {
        let field = app.descendants(matching: .any)["onboarding.invitation"].firstMatch
        guard field.exists else {
            let paste = app.buttons["onboarding.connect.paste"]
            if paste.exists { paste.tap() }
            return false
        }
        if shots { designShot(app, "design-pairing") }
        field.tap()
        field.typeText(invite)
        return true
    }

    /// The page number in "Step N of 8".
    private static func step(_ label: String) -> Int? {
        let words = label.split(separator: " ")
        guard words.count == 4, words[0] == "Step" else { return nil }
        return Int(words[1])
    }
}
