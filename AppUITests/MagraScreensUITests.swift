import XCTest

/// magra design review captures (MAGRA-W3): the main screens in light, dark and light at the largest
/// accessibility text size, on the scratch hub's synthetic fixture days, with an accessibility audit of each
/// tab. Runs only when the runner has TRACKEX_MAGRA_SHOTS=1 (pass TEST_RUNNER_TRACKEX_MAGRA_SHOTS=1 to
/// tools/e2e/ui-test.sh together with TRACKEX_UI_SHOTS), so the normal UI suite skips it. Screenshots are
/// keep-always PNG attachments named `magra-<mode>-<screen>`; audit findings are a text attachment per mode.
/// Nothing here deletes data or changes settings.
extension TrackexAppUITests {
    private enum ShotMode: String, CaseIterable {
        case light, dark, largeText = "ax5"

        var appearance: XCUIDevice.Appearance { self == .dark ? .dark : .light }
        var arguments: [String] {
            self == .largeText ? ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"] : []
        }
    }

    private var magraShotsRequested: Bool { ProcessInfo.processInfo.environment["TRACKEX_MAGRA_SHOTS"] == "1" }

    /// Welcome and the tracking page in light and dark, before any other first-run test; it ends on Welcome.
    func testAAAMagraWelcome() throws {
        try XCTSkipUnless(magraShotsRequested, "magra captures run only with TRACKEX_MAGRA_SHOTS=1")
        defer { XCUIDevice.shared.appearance = .dark }
        for mode in [ShotMode.light, .dark] {
            XCUIDevice.shared.appearance = mode.appearance
            let app = XCUIApplication()
            app.launchArguments = ["-trackexUITestReduceMotion", "on"]
            app.launch()
            let primary = app.buttons["onboarding.primary"]
            XCTAssertTrue(app.buttons["onboarding.sample"].waitForExistence(timeout: 30), "a fresh phone shows Welcome")
            magraShot(app, mode, "onboarding-welcome")
            primary.tap()
            let back = app.buttons["onboarding.back"]
            XCTAssertTrue(back.waitForExistence(timeout: 10), "Get Started opens the tracking page")
            magraShot(app, mode, "onboarding-tracking")
            back.tap()
            XCTAssertTrue(app.buttons["onboarding.sample"].waitForExistence(timeout: 10), "back to Welcome")
            app.terminate()
        }
    }

    /// The paired app's screens in each mode; these run last (after the deletion test, so five fixture days
    /// remain), one test per mode so each keeps within the per-test time allowance.
    func testZMagraScreensAtLargestTextSize() throws { try captureScreens(.largeText) }
    func testZMagraScreensDark() throws { try captureScreens(.dark) }
    func testZMagraScreensLight() throws { try captureScreens(.light) }

    private func captureScreens(_ mode: ShotMode) throws {
        try XCTSkipUnless(magraShotsRequested, "magra captures run only with TRACKEX_MAGRA_SHOTS=1")
        executionTimeAllowance = 300
        XCUIDevice.shared.appearance = mode.appearance
        defer { XCUIDevice.shared.appearance = .dark }
        var findings: [String] = []
        let app = XCUIApplication()
        try launchPaired(app, location: "always", extra: mode.arguments)
        captureTabs(app, mode, &findings)
        captureSettings(app, mode, &findings)
        for state in ["empty", "unreachable"] {
            try launchPaired(app, location: "always", extra: mode.arguments + ["-trackexUITestDays", state])
            selectTab(app, "tab.days", "Days")
            sleep(2)
            magraShot(app, mode, "days-\(state)")
        }
        let report = XCTAttachment(string: findings.isEmpty ? "no findings\n" : findings.joined(separator: "\n") + "\n")
        report.name = "magra-audit-\(mode.rawValue)"
        report.lifetime = .keepAlways
        add(report)
    }

    private func captureTabs(_ app: XCUIApplication, _ mode: ShotMode, _ findings: inout [String]) {
        selectTab(app, "tab.map", "Map")
        XCTAssertTrue(app.descendants(matching: .any)["map.view"].waitForExistence(timeout: 30), "map view")
        sleep(3)
        magraShot(app, mode, "map")
        audit(app, "map", &findings)

        selectTab(app, "tab.days", "Days")
        let rows = app.buttons.matching(identifier: "days.row")
        XCTAssertTrue(rows.element(boundBy: 0).waitForExistence(timeout: 30), "Days rows")
        magraShot(app, mode, "days")
        audit(app, "days", &findings)
        rows.element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts["day.pill"].waitForExistence(timeout: 15), "a row opens its Day")
        sleep(2)
        magraShot(app, mode, "day")
        audit(app, "day", &findings)
        openDayDetails(app)
        magraShot(app, mode, "day-details")
        audit(app, "day details", &findings)
        app.buttons["day.detailsDone"].tap()
        app.buttons["day.back"].tap()
    }

    private func captureSettings(_ app: XCUIApplication, _ mode: ShotMode, _ findings: inout [String]) {
        selectTab(app, "tab.settings", "Settings")
        XCTAssertTrue(app.descendants(matching: .any)["settings.list"].firstMatch.waitForExistence(timeout: 10), "Settings")
        magraShot(app, mode, "settings")
        audit(app, "settings", &findings)
        for (identifier, name) in [("settings.importGPX", "import"), ("settings.zones", "zones"), ("settings.watch", "watch"),
                                   ("settings.hub", "hub"), ("settings.diagnostics", "diagnostics")] {
            visit(app, app.buttons[identifier], mode, name, &findings)
        }
        let fixtures = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Magra fixtures")).firstMatch
        visit(app, fixtures, mode, "fixtures", &findings) {
            app.swipeUp()
            sleep(1)
            self.magraShot(app, mode, "fixtures-2")
            app.swipeUp()
            sleep(1)
            self.magraShot(app, mode, "fixtures-3")
        }
    }

    /// Scrolls Settings to `row`, opens it, captures and audits the page, then goes back to Settings.
    private func visit(_ app: XCUIApplication, _ row: XCUIElement, _ mode: ShotMode, _ name: String,
                       _ findings: inout [String], more: (() -> Void)? = nil) {
        tabButton(app, "tab.settings", "Settings").tap()
        for _ in 0..<10 where !row.isHittable {
            app.swipeUp()
            usleep(500_000)
        }
        guard row.isHittable else {
            findings.append("\(name): row not reachable")
            return
        }
        row.tap()
        sleep(2)
        magraShot(app, mode, name)
        audit(app, name, &findings)
        more?()
        let back = app.navigationBars.firstMatch.buttons.element(boundBy: 0)
        if back.exists { back.tap() }
        sleep(1)
        for _ in 0..<4 { app.swipeDown() }
    }

    /// Records every accessibility audit issue on the current screen without failing the test.
    private func audit(_ app: XCUIApplication, _ screen: String, _ findings: inout [String]) {
        var issues: [String] = []
        do {
            try app.performAccessibilityAudit(for: [.sufficientElementDescription, .hitRegion, .textClipped, .trait,
                                                    .elementDetection, .contrast, .dynamicType]) { issue in
                let element = issue.element.map { "\($0.elementType.rawValue) id=\($0.identifier) label=\($0.label)" } ?? "-"
                issues.append("\(screen): \(issue.auditType) \(issue.compactDescription) [\(element)]")
                return true
            }
        } catch {
            issues.append("\(screen): audit error \(error)")
        }
        findings += issues
    }

    private func magraShot(_ app: XCUIApplication, _ mode: ShotMode, _ screen: String) {
        designShot(app, "magra-\(mode.rawValue)-\(screen)")
    }
}
