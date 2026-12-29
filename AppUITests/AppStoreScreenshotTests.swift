import XCTest

/// App Store screenshots (docs/appstore/screenshots.md), taken from the sample data a customer reaches with
/// "Try with Sample Data" on Welcome; nothing is seeded. Runs only when the runner has
/// TRACKEX_APPSTORE_SHOTS=1 (tools/appstore/export-screenshots.sh passes it as TEST_RUNNER_TRACKEX_APPSTORE_SHOTS),
/// so the normal UI suite skips it. Each scene is a keep-always PNG attachment named `appstore-<nn>-<scene>`,
/// exported from the result bundle untouched.
@MainActor
final class TrackexAppStoreScreenshotTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TRACKEX_APPSTORE_SHOTS"] == "1",
                          "App Store screenshots run only with TRACKEX_APPSTORE_SHOTS=1")
    }

    func testCaptureAppStoreScenes() throws {
        executionTimeAllowance = 600
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en-GB)", "-AppleLocale", "en_GB", "-trackex-store-shots"]
        app.launch()

        // The visible entry on a fresh phone. A device that already shows the tabs is refused rather than
        // reused, so a stale state never ends up in the store pictures.
        let sample = app.buttons["onboarding.sample"]
        XCTAssertTrue(sample.waitForExistence(timeout: 60), "a fresh phone shows Welcome with Try with sample data")
        // 7. Welcome, taken first but placed last in the store order.
        sleep(2)
        shot(app, "appstore-07-welcome")
        if Self.reviewExtras { captureOnboardingReview(app, welcome: sample) }
        sample.tap()
        let chip = app.descendants(matching: .any)["map.sampleChip"].firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 30), "sample data opens on the map")
        // Entering starts routing the trips with Apple Maps (at most 8 s); the map reads them again once they land.
        sleep(Self.routeSettleSeconds)

        captureMapScenes(app)

        // 3. Days, newest first.
        tab(app, "tab.days", "Days").tap()
        let rows = app.buttons.matching(identifier: "days.row")
        XCTAssertTrue(rows.element(boundBy: 0).waitForExistence(timeout: 30), "sample days are listed")
        sleep(2)
        shot(app, "appstore-03-days")

        // The second row is the walk, run and bike day (DemoHistory day index 12), the most colourful one.
        captureDayScenes(app, row: rows.element(boundBy: 1))

        // 6. Settings while sample data is on: no account, connect your own hub.
        let settingsTab = tab(app, "tab.settings", "Settings")
        XCTAssertFalse((settingsTab.value as? String ?? "").contains("Tracking stopped") || settingsTab.label.contains("1"),
                       "no stop badge in sample data (\(settingsTab.label))")
        settingsTab.tap()
        XCTAssertTrue(app.descendants(matching: .any)["settings.connectHub"].firstMatch.waitForExistence(timeout: 15),
                      "Settings offers Connect your own hub")
        sleep(1)
        shot(app, "appstore-06-settings")
        if Self.reviewExtras { captureLicencesReview(app) }

        // Review captures (not store pictures): the map and a day again in dark appearance, when asked for with
        // TRACKEX_APPSTORE_DARK=1 (tools/appstore/export-screenshots.sh passes it through).
        guard ProcessInfo.processInfo.environment["TRACKEX_APPSTORE_DARK"] == "1" else { return }
        XCUIDevice.shared.appearance = .dark
        defer { XCUIDevice.shared.appearance = .light }
        tab(app, "tab.map", "Map").tap()
        sleep(4)
        shot(app, "appstore-review-map-dark")
        tab(app, "tab.days", "Days").tap()
        XCTAssertTrue(rows.element(boundBy: 1).waitForExistence(timeout: 30), "sample days are listed")
        rows.element(boundBy: 1).tap()
        XCTAssertTrue(app.staticTexts["day.pill"].waitForExistence(timeout: 20), "a Days row opens its day")
        sleep(4)
        shot(app, "appstore-review-day-dark")
        dayBack(app).tap()
    }

    /// Scenes 1 and 2: the fitted all-time map, then the town up close.
    private func captureMapScenes(_ app: XCUIApplication) {
        // 1. The all-time map in speed colours.
        let map = app.descendants(matching: .any)["map.view"]
        XCTAssertTrue(map.waitForExistence(timeout: 30), "map view")
        waitForMap(map)
        shot(app, "appstore-01-map")

        // 2. A closer look at the town: downtown dragged to the middle, then two double taps.
        // The sample's layout is fixed (DemoHistory): on the fitted map downtown sits right of the I-280 drive west.
        let window = app.windows.firstMatch
        let town = window.coordinate(withNormalizedOffset: Self.townOffset)
        let middle = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        // Held at the end so the map does not glide on, then zoomed where it was dropped.
        town.press(forDuration: 0.1, thenDragTo: middle, withVelocity: .slow, thenHoldForDuration: 0.5)
        sleep(2)
        for _ in 0..<2 {
            middle.doubleTap()
            sleep(2)
        }
        sleep(4)
        shot(app, "appstore-02-map-area")
    }

    /// Scenes 4 and 5 from a Days row, back on Days afterwards.
    private func captureDayScenes(_ app: XCUIApplication, row: XCUIElement) {
        // 4 and 5. One day's route in speed colours, then its readings and speed chart.
        row.tap()
        let pill = app.staticTexts["day.pill"]
        XCTAssertTrue(pill.waitForExistence(timeout: 20), "a Days row opens its day")
        sleep(4)
        shot(app, "appstore-04-day")
        let details = app.buttons["day.details"]
        XCTAssertTrue(details.waitForExistence(timeout: 10), "the day offers its details")
        details.tap()
        let sheet = app.descendants(matching: .any).matching(identifier: "day.detailsSheet").firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 10), "Day details opens")
        sleep(2)
        shot(app, "appstore-05-day-details")
        app.buttons["day.detailsDone"].tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10), "Day details closes")
        dayBack(app).tap()
        XCTAssertTrue(pill.waitForNonExistence(timeout: 10), "Back returns to Days")
    }

    /// Review capture (not a store picture): the first page after Welcome, then back to Welcome.
    private func captureOnboardingReview(_ app: XCUIApplication, welcome: XCUIElement) {
        app.buttons["onboarding.primary"].tap()
        let back = app.buttons["onboarding.back"]
        XCTAssertTrue(back.waitForExistence(timeout: 10), "Get Started opens the next first-run page")
        let heading = app.staticTexts.matching(identifier: "onboarding.title").firstMatch
        let privacy = expectation(for: NSPredicate(format: "label == %@", "Privacy"), evaluatedWith: heading)
        XCTAssertEqual(XCTWaiter().wait(for: [privacy], timeout: 10), .completed, "the page after Welcome is Privacy")
        sleep(2)
        shot(app, "appstore-review-onboarding-privacy")
        back.tap()
        XCTAssertTrue(welcome.waitForExistence(timeout: 10), "Back returns to Welcome")
        sleep(1)
    }

    /// Review capture (not a store picture): a pushed Settings page.
    private func captureLicencesReview(_ app: XCUIApplication) {
        let licences = app.descendants(matching: .any)["settings.licences"].firstMatch
        XCTAssertTrue(licences.waitForExistence(timeout: 10), "Settings lists Licences")
        licences.tap()
        XCTAssertTrue(app.descendants(matching: .any)["settings.licencesDetail"].firstMatch.waitForExistence(timeout: 10),
                      "Licences opens")
        sleep(2)
        shot(app, "appstore-review-licences")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        sleep(1)
    }

    /// Review captures besides the store scenes (the design review's before and after pictures), with
    /// TRACKEX_APPSTORE_EXTRA=1.
    private static var reviewExtras: Bool { ProcessInfo.processInfo.environment["TRACKEX_APPSTORE_EXTRA"] == "1" }

    /// The routing budget (`DemoRouteBook.resolve`) plus time for the map to read and draw the new lines.
    private static let routeSettleSeconds: UInt32 = 12

    /// Where the town's loops and streets fall on the fitted all-time map, as a fraction of the window.
    private static let townOffset = CGVector(dx: 0.71, dy: 0.43)

    /// Waits until the map reports its loaded days, then gives the tiles and the glow a moment to settle.
    private func waitForMap(_ map: XCUIElement) {
        let loaded = NSPredicate(format: "value MATCHES %@", "[0-9]+ recorded days?.*")
        XCTAssertEqual(XCTWaiter().wait(for: [expectation(for: loaded, evaluatedWith: map)], timeout: 45), .completed,
                       "the map holds the sample days (saw \(map.value as? String ?? "nil"))")
        sleep(5)
    }

    private func tab(_ app: XCUIApplication, _ identifier: String, _ title: String) -> XCUIElement {
        let byIdentifier = app.buttons[identifier]
        let button = byIdentifier.exists ? byIdentifier : app.tabBars.buttons[title]
        XCTAssertTrue(button.waitForExistence(timeout: 15), "the \(title) tab shows")
        return button
    }

    /// A keep-always PNG of the app's screen; fails when a system alert covers it.
    private func shot(_ app: XCUIApplication, _ name: String) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCTAssertFalse(springboard.alerts.firstMatch.exists, "no system alert covers \(name)")
        XCTAssertFalse(app.alerts.firstMatch.exists, "no app alert covers \(name)")
        let attachment = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation,
                                       uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
