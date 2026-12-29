import XCTest

// MARK: First run

extension TrackexAppUITests {
    /// Runs before the sample and pairing walks, and returns the fresh installation to Welcome.
    func testAccessibilityFirstUseCapture() {
        let app = XCUIApplication()
        app.launchArguments = [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
            "-trackexUITestReduceMotion", "on",
            "-trackexUITestLocationRequest", "denied"
        ]
        app.launch()

        let primary = app.buttons["onboarding.primary"]
        let sample = app.buttons["onboarding.sample"]
        XCTAssertTrue(sample.waitForExistence(timeout: 30), "Welcome is reachable at the largest text size")
        XCTAssertTrue(sample.isHittable)
        XCTAssertEqual(primary.label, "Get Started")
        XCTAssertGreaterThanOrEqual(primary.frame.height, 48)
        designShot(app, "design-welcome-large-text-reduce-motion")

        primary.tap()
        // Privacy comes first, so the notice is read before Location is asked.
        let privacyContinue = NSPredicate(format: "label == %@", "Continue")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: privacyContinue, evaluatedWith: primary)], timeout: 10), .completed)
        primary.tap()
        // The app's button is Continue; the permission choice is the system prompt that follows (#289).
        let locationTitle = NSPredicate(format: "label == %@", "Location access")
        let heading = app.staticTexts.matching(identifier: "onboarding.title").firstMatch
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: locationTitle, evaluatedWith: heading)], timeout: 10), .completed)
        XCTAssertEqual(primary.label, "Continue")
        primary.tap()
        let denied = app.staticTexts.matching(identifier: "onboarding.title").firstMatch
        let deniedTitle = NSPredicate(format: "label == %@", "Allow background tracking")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: deniedTitle, evaluatedWith: denied)], timeout: 10), .completed)
        XCTAssertEqual(primary.label, "Open Settings")
        XCTAssertTrue(primary.isHittable)
        XCTAssertTrue(app.buttons["onboarding.secondary"].isHittable, "Continue anyway stays available")
        designShot(app, "design-onboarding-location-denied")

        let back = app.buttons["onboarding.back"]
        XCTAssertTrue(back.isHittable)
        back.tap()
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.tap()
        XCTAssertTrue(sample.waitForExistence(timeout: 10), "The following first-run tests start at Welcome")
    }

    /// A first run through all eight pages (`walkOnboarding`), pairing on Connect, ending on the tab bar. Page 7
    /// may be left out only with `zonesSettled`: a fresh or reset install has still to be asked about its zones,
    /// with or without Health.
    func pairAndFinishOnboarding(
        _ app: XCUIApplication, invite: String, shots: Bool = false, zonesSettled: Bool = false
    ) {
        let (typed, seen) = walkOnboarding(app, invite: invite, shots: shots)
        XCTAssertTrue(waitForTab(app, "tab.map", "Map", timeout: 10), "first run ends on the Map tab")
        XCTAssertTrue(typed, "Connect paired by pasting the invitation")
        let required: Set<Int> = zonesSettled ? [1, 2, 3, 4, 5, 6, 8] : [1, 2, 3, 4, 5, 6, 7, 8]
        XCTAssertTrue(seen.isSuperset(of: required), "every page was shown (\(seen.sorted()))")
    }

    /// Takes each first-run page shown ("Step N of 8" on `onboarding.progress`) with the pinned actions
    /// (`onboarding.primary`, `onboarding.secondary`) until the tab bar shows or two minutes pass: Tracking is
    /// passed with "Continue Anyway", so Location is never asked; Connect pastes the invitation into
    /// `onboarding.invitation`; page 7 starts without zones and skips Health; page 8 allows the
    /// stop alert. With `shots`, Welcome and Connect are attached. Returns whether it typed and the pages seen.
    func walkOnboarding(_ app: XCUIApplication, invite: String, shots: Bool = false) -> (typed: Bool, seen: Set<Int>) {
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
                if shots, !seen.contains(step) { designShot(app, "onboarding-step-\(step)") }
                seen.insert(step)
                takeOnboardingStep(app, step: step, invite: invite, typed: &typed, shots: shots)
            }
            usleep(500_000)
        }
        return (typed, seen)
    }

    /// One move on page `step`.
    private func takeOnboardingStep(_ app: XCUIApplication, step: Int, invite: String, typed: inout Bool, shots: Bool) {
        let primary = app.buttons["onboarding.primary"]
        let secondary = app.buttons["onboarding.secondary"]
        switch step {
        case 1:
            let sample = app.buttons["onboarding.sample"]
            XCTAssertEqual(sample.label, "Try with Sample Data")
            XCTAssertGreaterThanOrEqual(sample.frame.height, minimumTargetSide)
            XCTAssertEqual(primary.label, "Get Started")
            XCTAssertGreaterThanOrEqual(primary.frame.height, 48)
            if primary.exists, primary.isEnabled { primary.tap() }
        case 3:
            // "Continue Anyway": the system Location prompt never shows.
            if secondary.exists { secondary.tap() }
        case 5 where !typed:
            typed = pasteInvitation(app, invite: invite, shots: shots)
        case 7:
            // A fresh install waits for its zones (DEC-062): "Start Without Zones", then "Skip for Now" on Health,
            // so no Health import in the UI test. Each is the page's secondary action.
            // The two ways to go on without zones have the same effect, so the page offers one. Counted before the
            // page is read, so a page that moves on in between is not counted against it.
            let without = NSPredicate(format: "label == %@ OR label == %@", "Start Without Zones", "No Zones to Restore")
            let offered = app.buttons.matching(without).count
            if primary.exists, primary.label == "Choose Places" {
                XCTAssertEqual(offered, 1, "start without zones is offered once")
            }
            if secondary.exists { secondary.tap() }
        default:
            if primary.exists, primary.isEnabled { primary.tap() }
        }
    }

    /// Connect: types the invitation into `onboarding.invitation`, revealing it first with Paste Invitation: the
    /// pinned primary where the simulator has no scanner, else the `onboarding.connect.paste` link. The page
    /// offers it once, never both. True once typed.
    private func pasteInvitation(_ app: XCUIApplication, invite: String, shots: Bool) -> Bool {
        let field = app.descendants(matching: .any)["onboarding.invitation"].firstMatch
        guard field.exists else {
            let link = app.buttons["onboarding.connect.paste"]
            let primary = app.buttons["onboarding.primary"]
            let pastes = app.buttons.matching(NSPredicate(format: "label == %@", "Paste Invitation"))
            XCTAssertLessThanOrEqual(pastes.count, 1, "Paste Invitation is offered once")
            XCTAssertFalse(app.otherElements["onboarding.connect.finder"].exists, "no scanner card at rest")
            if link.exists {
                link.tap()
            } else if primary.exists, primary.label == "Paste Invitation" {
                primary.tap()
            }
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
