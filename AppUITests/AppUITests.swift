import XCTest

/// Drives the real app against a scratch hub that `tools/e2e/ui-test.sh` seeded with six days: one in
/// 2024 and five in 2025, of which three are in June 2025, the latest on 2025-06-16. Every day follows
/// one straight route, so a tap at the centre of the fitted map lands on it. The script passes the hub's
/// invitation line in `TRACKEX_INVITE` and the day counts it expects in `TRACKEX_E2E_*`. The tests also
/// attach the design review screenshots (DEC-027) the compact layout's checklist asks for: the map healthy,
/// with one day's single-visit route, with speed on, stopped and stopped with the strip open; Day at rest and
/// with details open; Status healthy, faulted and its Upload details and Hub pages; Zones empty, with a list
/// and editing; Import; and the map, Day and Day details at the largest accessibility text size.
@MainActor
final class TrackexAppUITests: XCTestCase {
    /// The latest seeded day, 2025-06-16, as the day pill reads it.
    private let latestDayTitle = "Mon 16 Jun 2025"

    override func setUp() {
        continueAfterFailure = false
    }

    func testMapPeriodsSpeedDayAndDeletion() throws {
        // The design captures push this test past the 120 s default; ui-test.sh allows up to 300 s, all of it here.
        executionTimeAllowance = 300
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

        checkSpeedAndSingleVisit(app)

        // A tapped route opens its day.
        openDayFromRoute(app)
        let pill = app.staticTexts["day.pill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 15), "tapping the route opens its day")
        XCTAssertEqual(pill.label, latestDayTitle, "the day bar shows \(latestDayTitle)")
        let summary = app.descendants(matching: .any).matching(identifier: "day.summary").firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 10), "the day's readings sit under the date")
        XCTAssertGreaterThanOrEqual(summary.frame.minY, pill.frame.maxY, "the readings are under the date")
        designShot(app, "design-day")

        // Day details holds the readings, the chart, Export GPX and Delete this day. Deleting closes the
        // details, and the day view dismisses itself once the hub confirms, so the pass condition is the
        // map without the day; ui-test.sh then asks the hub whether the day is gone.
        openDayDetails(app)
        XCTAssertTrue(app.buttons["day.exportGPX"].waitForExistence(timeout: 5), "Day details offers Export GPX")
        let delete = app.buttons["day.delete"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5), "Day details offers Delete this day")
        // The sheet opens at the medium detent with Delete below the fold: drag it up until the row is on screen.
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
        XCTAssertTrue(
            app.staticTexts["map.dayCount"].waitForExistence(timeout: 45), "the day view closes after the hub confirms")
        XCTAssertTrue(pill.waitForNonExistence(timeout: 5), "the deleted day is no longer open")

        chooseInStrip(app, ["map.strip.all"])
        waitForDayCount(app, "5 days", "the deleted day is gone from the map")
        closeStrip(app)

        checkStatusNavigation(app)
        checkZones(app)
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

    /// At the largest accessibility text size the map bar and the day bar keep every control in its own 44 pt
    /// cell and never truncate, and Day details reaches every reading and action (`DayBarUITests.swift`).
    /// Runs after the deletion test (alphabetical order, which is also what leaves the app paired), so it opens
    /// 2025-06-15, the latest day left, and changes nothing.
    func testXDayBarAtLargestTextSize() throws {
        let app = XCUIApplication()
        try launchOnMap(
            app, location: "always",
            extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        chooseInStrip(app, ["map.strip.year.2025", "map.strip.month.6", "map.strip.day.2025-06-15"])
        waitForDayCount(app, "1 day", "day period")
        closeStrip(app)  // at this size the strip covers the map, so the period closes it
        checkMapBarAtLargestTextSize(app)
        openDayFromRoute(app)
        checkDayBarAtLargestTextSize(app, title: "Sun 15 Jun 2025")
        app.buttons["day.back"].tap()
        checkZonesAtLargestTextSize(app)
    }

    /// The stop row names the Location cause with one Fix button, and the map's Status cell stays a neutral
    /// ellipsis meanwhile; with Location set to Always and precise the row is gone. Each launch sets the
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
                designShot(app, "design-map-stopped")
                expectBannerWithStrip(app)
                captureFaultedStatus(app)
                expectFixOpensSettings(app)
            }
        }
        // The literal equals `TTReduceTransparencyOverride.uiTestArgument`: the floating surfaces draw opaque.
        try launchOnMap(app, location: "always", extra: ["-trackexUITestReduceTransparency"])
        designShot(app, "design-map-reduce-transparency")
        let banner = app.descendants(matching: .any).matching(identifier: "map.stopBanner").firstMatch
        XCTAssertTrue(banner.waitForNonExistence(timeout: 10), "no stop banner while tracking runs")
        XCTAssertFalse(app.buttons["map.stopBanner.fix"].exists, "no Fix button while tracking runs")
    }

    // MARK: Helpers

    /// The speed button shows the legend; a tap on the map while the strip is open only closes it; one day's
    /// single-visit route is captured in the glow over the veiled map.
    private func checkSpeedAndSingleVisit(_ app: XCUIApplication) {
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
        XCTAssertFalse(app.staticTexts["day.pill"].exists, "the closing tap opens no day")
        speedButton.tap()  // speed off again: one day's single-visit route in the glow over the veiled map
        XCTAssertTrue(legend.waitForNonExistence(timeout: 5), "speed off hides the legend")
        designShot(app, "design-map-single-visit")
    }

    /// Taps the fitted route of the one-day period, which opens its day.
    func openDayFromRoute(_ app: XCUIApplication) {
        let map = app.descendants(matching: .any)["map.view"]
        let frame = map.frame
        // The map fits the route into the area between a 120 pt top and 160 pt bottom inset.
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

    /// The row shows "Tracking stopped", the cause and exactly one Fix button; Status stays neutral.
    private func expectStopBanner(_ app: XCUIApplication, cause: String) {
        let label = app.staticTexts["map.stopBanner.cause"]
        XCTAssertTrue(label.waitForExistence(timeout: 15), "the stop banner shows (\(cause))")
        let match = NSPredicate(format: "label == %@", cause)
        let result = XCTWaiter().wait(for: [expectation(for: match, evaluatedWith: label)], timeout: 15)
        XCTAssertEqual(result, .completed, "the banner names \(cause) (saw \(label.label))")
        XCTAssertTrue(app.staticTexts["Tracking stopped"].firstMatch.exists, "the banner title")
        XCTAssertEqual(app.buttons.matching(identifier: "map.stopBanner.fix").count, 1, "one Fix button")
        let status = app.buttons["map.menu"]
        XCTAssertTrue(status.waitForExistence(timeout: 5), "the Status cell shows")
        XCTAssertEqual(status.label, "Status")
        XCTAssertEqual(status.value as? String ?? "", "", "the stop row, not the Status cell, carries the stop")
        let row = app.descendants(matching: .any).matching(identifier: "map.stopBanner").firstMatch
        let bar = app.descendants(matching: .any).matching(identifier: "map.bar").firstMatch
        XCTAssertGreaterThanOrEqual(row.frame.minY, bar.frame.maxY, "the stop row sits under the bar")
        XCTAssertGreaterThanOrEqual(app.buttons["map.stopBanner.fix"].frame.height, 44, "Fix has a 44 pt cell")
    }

    /// The row keeps its place under the bar while the time strip opens below it; a design screenshot
    /// records that state.
    private func expectBannerWithStrip(_ app: XCUIApplication) {
        let banner = app.descendants(matching: .any).matching(identifier: "map.stopBanner").firstMatch
        let before = banner.frame.minY
        chooseInStrip(app, [])
        XCTAssertTrue(banner.waitForExistence(timeout: 5), "the stop row stays while the strip is open")
        XCTAssertEqual(banner.frame.minY, before, accuracy: 1, "the stop row keeps its place")
        XCTAssertGreaterThanOrEqual(strip(app).frame.minY, banner.frame.maxY, "the strip opens under the stop row")
        XCTAssertTrue(app.buttons["map.stopBanner.fix"].isHittable, "Fix stays tappable while the strip is open")
        designShot(app, "design-map-stopped-strip")
        closeStrip(app)
    }

    /// Status during a stop: the stop leads, with Open Settings; the strip closes before Status opens.
    private func captureFaultedStatus(_ app: XCUIApplication) {
        app.buttons["map.menu"].tap()
        let headline = app.descendants(matching: .any)["sync.headline"]
        XCTAssertTrue(headline.waitForExistence(timeout: 10), "Status opens")
        XCTAssertTrue(headline.label.hasPrefix("Tracking stopped"), "the stop leads Status (\(headline.label))")
        XCTAssertTrue(app.buttons["sync.openSettings"].exists, "Status offers Open Settings for the stop")
        designShot(app, "design-status-faulted")
        app.buttons["status.done"].tap()
        XCTAssertTrue(headline.waitForNonExistence(timeout: 10), "Done closes Status")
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
    func launchOnMap(_ app: XCUIApplication, location: String, extra: [String] = []) throws {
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

    func goBackToMap(_ app: XCUIApplication, from title: String) {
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
    func strip(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "map.strip").firstMatch
    }

    /// Opens the time strip from the pill if it is closed, then taps each chip in turn.
    func chooseInStrip(_ app: XCUIApplication, _ chips: [String]) {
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
    func closeStrip(_ app: XCUIApplication) {
        app.descendants(matching: .any).matching(identifier: "map.period").firstMatch.tap()
        XCTAssertTrue(strip(app).waitForNonExistence(timeout: 5), "the pill closes the time strip")
    }

    private func dayCountText(_ app: XCUIApplication) -> String {
        app.staticTexts["map.dayCount"].label
    }

    func waitForDayCount(_ app: XCUIApplication, _ text: String, _ message: String) {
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
        // A fresh install waits for its zones (DEC-062); the fixture has none to restore.
        let noZones = app.buttons["zones.restoring.none"]
        if noZones.exists { noZones.tap() }
        XCTAssertTrue(
            app.buttons["onboarding.places"].waitForExistence(timeout: 10), "places to leave out come before the import")
        finish.tap()
    }
}
