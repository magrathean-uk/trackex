import XCTest

/// Drives the real app against a scratch hub that `tools/e2e/ui-test.sh` seeded with six days: one in
/// 2024 and five in 2025, of which three are in June 2025, the latest on 2025-06-16. Every day follows
/// one straight route, so a tap at the centre of the fitted map lands on it. The script passes the hub's
/// invitation line in `TRACKEX_INVITE` and the day counts it expects in `TRACKEX_E2E_*`. The main test also
/// attaches the design review screenshots `design-onboarding`, `design-pairing`, `design-map`, `design-day`,
/// `design-map-speed`, `design-zones`, `design-import`, `design-sync` and `design-settings` (DEC-027).
@MainActor
final class TrackexAppUITests: XCTestCase {
    /// The latest seeded day, 2025-06-16, as the day pill reads it.
    private let latestDayTitle = "Mon 16 Jun 2025"

    override func setUp() {
        continueAfterFailure = false
    }

    func testMapPeriodsSpeedDayAndDeletion() throws {
        // The design captures push this test past the 120 s default; ui-test.sh allows up to 300 s.
        executionTimeAllowance = 240
        let env = ProcessInfo.processInfo.environment
        let invite = try XCTUnwrap(env["TRACKEX_INVITE"], "TRACKEX_INVITE is not set; run tools/e2e/ui-test.sh")

        let app = XCUIApplication()
        app.launch()
        pairAndFinishOnboarding(app, invite: invite, shots: true)

        // The map shows routes: the all-time count appears and the map view exists.
        XCTAssertTrue(app.descendants(matching: .any)["map.view"].waitForExistence(timeout: 30), "map view")
        waitForDayCount(app, "6 days", "all time shows every seeded day")

        checkStripChoices(app)
        designShot(app, "design-map")

        // The round speed button shows the legend.
        let legend = app.descendants(matching: .any)["map.speedLegend"]
        XCTAssertFalse(legend.exists, "legend hidden while speed colours are off")
        let speedButton = app.buttons["map.speed"]
        XCTAssertTrue(speedButton.waitForExistence(timeout: 5))
        speedButton.tap()
        XCTAssertTrue(legend.waitForExistence(timeout: 5), "speed button shows the legend")
        designShot(app, "design-map-speed")

        // A tap on the map while the strip is open only closes it.
        chooseInStrip(app, ["map.strip.year.2025", "map.strip.month.6", "map.strip.day.2025-06-16"])
        waitForDayCount(app, "1 day", "day period")
        let map = app.descendants(matching: .any)["map.view"]
        map.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75)).tap()
        XCTAssertTrue(strip(app).waitForNonExistence(timeout: 5), "a map tap closes the strip")
        XCTAssertFalse(app.descendants(matching: .any)["day.pill"].exists, "the closing tap opens no day")

        // A tapped route opens its day.
        openDayFromRoute(app)
        // SwiftUI hands the pill's identifier down to its children, so the date is checked on its own.
        let pill = app.descendants(matching: .any).matching(identifier: "day.pill").firstMatch
        XCTAssertTrue(pill.waitForExistence(timeout: 15), "tapping the route opens its day")
        XCTAssertTrue(
            app.staticTexts[latestDayTitle].waitForExistence(timeout: 5), "the day pill shows \(latestDayTitle)")
        designShot(app, "design-day")

        // Delete-this-day removes it: expand the strip, delete and confirm. The day view dismisses itself
        // once the hub confirms, so the pass condition is the map without the day; ui-test.sh then asks
        // the hub whether the day is gone.
        let strip = app.descendants(matching: .any).matching(identifier: "day.strip")
        XCTAssertTrue(strip.firstMatch.waitForExistence(timeout: 5), "the day strip shows")
        print("ui-test: day.strip matches \(strip.count) element(s)")
        strip.firstMatch.tap()
        let delete = app.buttons["day.delete"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "the expanded strip shows Delete")
        delete.tap()
        let alert = app.alerts["Delete this day?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Delete"].tap()
        XCTAssertTrue(
            app.staticTexts["map.dayCount"].waitForExistence(timeout: 45), "the day view closes after the hub confirms")
        XCTAssertTrue(pill.waitForNonExistence(timeout: 5), "the deleted day is no longer open")

        chooseInStrip(app, ["map.strip.all"])
        waitForDayCount(app, "5 days", "the deleted day is gone from the map")
        closeStrip(app)

        checkMenuNavigation(app)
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

    /// At the largest accessibility text size the day pill grows to fit its date (40 pt minimum, no fixed
    /// height): the date shows in full, the chevrons stay 40 pt tall (tap area 44 pt) and the pill is at
    /// least 40 pt tall.
    /// Runs after the deletion test (alphabetical order, which is also what leaves the app paired), so it opens
    /// 2025-06-15, the latest day left, and changes nothing.
    func testXDayPillGrowsAtLargestTextSize() throws {
        let app = XCUIApplication()
        try launchOnMap(
            app, location: "always",
            extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        chooseInStrip(app, ["map.strip.year.2025", "map.strip.month.6", "map.strip.day.2025-06-15"])
        waitForDayCount(app, "1 day", "day period")
        closeStrip(app)  // at this size the strip covers the map, so the pill closes it
        openDayFromRoute(app)
        let pill = app.descendants(matching: .any).matching(identifier: "day.pill").firstMatch
        let opened = pill.waitForExistence(timeout: 15)
        designShot(app, "design-day-large-text")
        XCTAssertTrue(opened, "tapping the route opens its day")
        let title = app.staticTexts["Sun 15 Jun 2025"]
        XCTAssertTrue(title.waitForExistence(timeout: 5), "the day pill shows the date")
        XCTAssertGreaterThanOrEqual(pill.frame.height, max(40, title.frame.height), "the pill fits its date")
        for label in ["Previous day", "Next day"] {
            XCTAssertGreaterThanOrEqual(app.buttons[label].frame.height, 40, "\(label) is at least 40 pt tall")
        }
        XCTAssertFalse(title.label.contains("…"), "the date is not truncated")
        checkExpandedStripAtLargestTextSize(app)
    }

    /// Opens the expanded strip at the largest text size: every figure shows inside the screen, the strip
    /// stays under the top chrome (it scrolls instead of growing), and MapKit's attribution, which the map
    /// lifts above the strip, is not covered by it.
    private func checkExpandedStripAtLargestTextSize(_ app: XCUIApplication) {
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

    /// The stop banner names the Location cause with one Fix button, and the status dot reads Tracking
    /// stopped meanwhile; with Location set to Always and precise the banner is gone. Each launch sets the
    /// Location setting through the app's UI-test launch argument, so the test never drives iOS Settings; with
    /// Location off it also opens the time strip and checks that Fix brings Settings to the front.
    func testStopBannerForEachLocationSetting() throws {
        let app = XCUIApplication()
        for (state, cause) in [
            ("whileUsing", "Location is set to While Using"), ("off", "Location is off"),
            ("preciseOff", "Precise location is off")
        ] {
            try launchOnMap(app, location: state)
            expectStopBanner(app, cause: cause)
            if state == "off" {
                expectBannerWithStrip(app)
                expectFixOpensSettings(app)
            }
        }
        try launchOnMap(app, location: "always")
        let banner = app.descendants(matching: .any).matching(identifier: "map.stopBanner").firstMatch
        XCTAssertTrue(banner.waitForNonExistence(timeout: 10), "no stop banner while tracking runs")
        XCTAssertFalse(app.buttons["map.stopBanner.fix"].exists, "no Fix button while tracking runs")
    }

    // MARK: Helpers

    /// Taps the fitted route of the one-day period, which opens its day.
    private func openDayFromRoute(_ app: XCUIApplication) {
        let map = app.descendants(matching: .any)["map.view"]
        let frame = map.frame
        // The map fits the route into the area between a 120 pt top and 160 pt bottom inset.
        let dy = (120 + (frame.height - 160)) / 2 / frame.height
        map.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: dy)).tap()
    }

    /// A keep-always PNG screenshot for the design review (DEC-027), taken once the screen has had a second
    /// to finish its transition; with TRACKEX_UI_SHOTS set, ui-test.sh exports it as `<name>.png`.
    private func designShot(_ app: XCUIApplication, _ name: String) {
        sleep(1)
        let shot = XCTAttachment(data: app.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// The banner shows "Tracking stopped", the cause and exactly one Fix button; the dot is red.
    private func expectStopBanner(_ app: XCUIApplication, cause: String) {
        let label = app.staticTexts["map.stopBanner.cause"]
        XCTAssertTrue(label.waitForExistence(timeout: 15), "the stop banner shows (\(cause))")
        let match = NSPredicate(format: "label == %@", cause)
        let result = XCTWaiter().wait(for: [expectation(for: match, evaluatedWith: label)], timeout: 15)
        XCTAssertEqual(result, .completed, "the banner names \(cause) (saw \(label.label))")
        XCTAssertTrue(app.staticTexts["Tracking stopped"].firstMatch.exists, "the banner title")
        XCTAssertEqual(app.buttons.matching(identifier: "map.stopBanner.fix").count, 1, "one Fix button")
        let dot = app.descendants(matching: .any).matching(identifier: "map.statusDot").firstMatch
        XCTAssertTrue(dot.waitForExistence(timeout: 5), "the status dot shows")
        XCTAssertTrue(dot.label.hasPrefix("Tracking stopped"), "the status dot is red (\(dot.label))")
    }

    /// The banner stays while the time strip is open (it moves above the bottom right buttons); a
    /// keep-always screenshot records that state.
    private func expectBannerWithStrip(_ app: XCUIApplication) {
        chooseInStrip(app, [])
        let banner = app.descendants(matching: .any).matching(identifier: "map.stopBanner").firstMatch
        XCTAssertTrue(banner.waitForExistence(timeout: 5), "the stop banner stays while the strip is open")
        XCTAssertTrue(app.buttons["map.stopBanner.fix"].isHittable, "Fix stays tappable while the strip is open")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "stop-banner-with-strip"
        shot.lifetime = .keepAlways
        add(shot)
        closeStrip(app)
    }

    /// Fix brings iOS Settings to the foreground; the test takes no step inside Settings and returns.
    private func expectFixOpensSettings(_ app: XCUIApplication) {
        app.buttons["map.stopBanner.fix"].tap()
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        XCTAssertTrue(settings.wait(for: .runningForeground, timeout: 15), "Fix opens iOS Settings")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "trackex is back in front")
    }

    /// Launches the app with Location set to `location` (the app's UI-test launch argument) and waits for
    /// the map, pairing first when an earlier test has not.
    private func launchOnMap(_ app: XCUIApplication, location: String, extra: [String] = []) throws {
        // The literal must equal `LocationSetting.uiTestArgument` (App/iOS/Shell/Permissions.swift), which the app
        // reads; the UI test target cannot import app code.
        app.launchArguments = ["-trackexUITestLocation", location] + extra
        app.launch()
        let menu = app.buttons["map.menu"]
        if !menu.waitForExistence(timeout: 15) {
            let invite = try XCTUnwrap(
                ProcessInfo.processInfo.environment["TRACKEX_INVITE"], "TRACKEX_INVITE is not set; run tools/e2e/ui-test.sh")
            pairAndFinishOnboarding(app, invite: invite)
        }
        XCTAssertTrue(menu.waitForExistence(timeout: 30), "the map shows (Location \(location))")
    }

    /// The map is the root of one stack with no tab bar; its menu reaches Zones, Import, Sync and
    /// Settings, and Settings keeps its rows and the hidden Diagnostics entry.
    private func checkMenuNavigation(_ app: XCUIApplication) {
        XCTAssertEqual(app.tabBars.count, 0, "no tab bar")
        let menu = app.buttons["map.menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "menu button on the map")

        for (title, item) in [("Zones", "zones"), ("Import", "importData")] {
            openMenuItem(app, title, item)
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10), "menu opens \(title)")
            XCTAssertEqual(app.tabBars.count, 0, "no tab bar on \(title)")
            if item == "zones" {
                XCTAssertTrue(app.buttons["zones.addHere"].waitForExistence(timeout: 10), "Zones offers Add zone here")
            }
            designShot(app, item == "zones" ? "design-zones" : "design-import")
            goBackToMap(app, from: title)
        }

        openMenuItem(app, "Sync", "sync")
        // The sheet has no title bar (sync.html); its headline line identifies it.
        let sync = app.descendants(matching: .any)["sync.headline"]
        XCTAssertTrue(sync.waitForExistence(timeout: 10), "menu opens Sync")
        XCTAssertTrue(app.staticTexts["Pending deletions"].exists, "Sync shows the deletion count")
        designShot(app, "design-sync")
        app.swipeDown(velocity: .fast)
        XCTAssertTrue(sync.waitForNonExistence(timeout: 10), "the Sync sheet closes")

        openMenuItem(app, "Settings", "settings")
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 10), "menu opens Settings")
        for row in ["Address", "Pairing", "Last upload", "Queue", "Held back points", "Pending deletions", "Watch"] {
            XCTAssertTrue(app.staticTexts[row].waitForExistence(timeout: 5), "Settings keeps the \(row) row")
        }
        designShot(app, "design-settings")
        let build = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "build ")).firstMatch
        if !build.isHittable { app.swipeUp() }
        XCTAssertTrue(build.waitForExistence(timeout: 5), "Settings shows the build line")
        for _ in 0..<5 { build.tap() }
        XCTAssertTrue(app.navigationBars["Diagnostics"].waitForExistence(timeout: 10), "five taps open Diagnostics")
        goBackToMap(app, from: "Diagnostics")
        goBackToMap(app, from: "Settings")
    }

    private func openMenuItem(_ app: XCUIApplication, _ title: String, _ item: String) {
        app.buttons["map.menu"].tap()
        let entry = app.buttons["map.menu.\(item)"]
        XCTAssertTrue(entry.waitForExistence(timeout: 5), "menu lists \(title)")
        entry.tap()
    }

    private func goBackToMap(_ app: XCUIApplication, from title: String) {
        let bar = app.navigationBars[title]
        bar.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(bar.waitForNonExistence(timeout: 10), "back from \(title)")
    }

    /// The pill opens the time strip; each choice in it changes the visible day count at once.
    private func checkStripChoices(_ app: XCUIApplication) {
        var seen: [String: String] = [:]
        for (chip, expected) in [
            ("map.strip.year.2025", "5 days"), ("map.strip.month.6", "3 days"),
            ("map.strip.day.2025-06-16", "1 day"), ("map.strip.all", "6 days")
        ] {
            chooseInStrip(app, [chip])
            waitForDayCount(app, expected, "\(chip) shows \(expected)")
            seen[chip] = dayCountText(app)
        }
        XCTAssertEqual(Set(seen.values).count, 4, "each choice gives a different count: \(seen)")
        closeStrip(app)
    }

    /// The time strip under the period pill.
    private func strip(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "map.strip").firstMatch
    }

    /// Opens the time strip from the pill if it is closed, then taps each chip in turn.
    private func chooseInStrip(_ app: XCUIApplication, _ chips: [String]) {
        if !strip(app).exists {
            let pill = app.descendants(matching: .any).matching(identifier: "map.period").firstMatch
            XCTAssertTrue(pill.waitForExistence(timeout: 5), "period pill")
            pill.tap()
            XCTAssertTrue(strip(app).waitForExistence(timeout: 5), "the pill opens the time strip")
        }
        for chip in chips {
            let button = app.buttons[chip]
            XCTAssertTrue(button.waitForExistence(timeout: 5), "strip shows \(chip)")
            button.tap()
        }
    }

    /// Closes the time strip by tapping the pill again.
    private func closeStrip(_ app: XCUIApplication) {
        app.descendants(matching: .any).matching(identifier: "map.period").firstMatch.tap()
        XCTAssertTrue(strip(app).waitForNonExistence(timeout: 5), "the pill closes the time strip")
    }

    private func dayCountText(_ app: XCUIApplication) -> String {
        app.staticTexts["map.dayCount"].label
    }

    private func waitForDayCount(_ app: XCUIApplication, _ text: String, _ message: String) {
        let label = app.staticTexts["map.dayCount"]
        XCTAssertTrue(label.waitForExistence(timeout: 30), "day count label: \(message)")
        let match = NSPredicate(format: "label == %@", text)
        let result = XCTWaiter().wait(for: [expectation(for: match, evaluatedWith: label)], timeout: 30)
        XCTAssertEqual(result, .completed, "\(message) (saw \(label.label))")
    }
}

// MARK: First run

extension TrackexAppUITests {
    /// Walks the first-run flow: the notifications explanation and its system alert, pairing by pasting the
    /// invitation, then Finish. The phone asks for no Motion access; Location is refused (see below).
    /// With `shots`, the first onboarding screen and the pairing screen are attached as design screenshots.
    fileprivate func pairAndFinishOnboarding(_ app: XCUIApplication, invite: String, shots: Bool = false) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let field = app.textFields["Invitation"]
        let finish = app.buttons["Finish"]
        let deadline = Date().addingTimeInterval(90)
        var typed = false
        var onboardingShot = !shots
        while Date() < deadline {
            if finish.exists { break }
            if field.exists, !typed {
                if shots { designShot(app, "design-pairing") }
                field.tap()
                field.typeText(invite)
                typed = true
                let pair = app.buttons["Pair"]
                XCTAssertTrue(pair.waitForExistence(timeout: 5))
                pair.tap()
            } else if !typed, let step = ["Continue", "Continue anyway"].map({ app.buttons[$0] }).first(where: \.exists) {
                if !onboardingShot {
                    designShot(app, "design-onboarding")
                    onboardingShot = true
                }
                step.tap()
            }
            let alert = springboard.alerts.firstMatch
            if alert.exists {
                // Location is refused so the tracking engine stays idle during the test; everything else is allowed.
                let aboutLocation = alert.label.localizedCaseInsensitiveContains("location")
                let button = alert.buttons[aboutLocation ? "Don\u{2019}t Allow" : "Allow"]
                let fallback = alert.buttons.element(boundBy: 0)
                (button.exists ? button : fallback).tap()
            }
            usleep(500_000)
        }
        XCTAssertTrue(finish.exists, "onboarding reaches Finish after pairing")
        XCTAssertTrue(app.buttons["onboarding.places"].exists, "places to leave out come before the import")
        finish.tap()
    }
}
