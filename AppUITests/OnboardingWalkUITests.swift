import XCTest

// MARK: First run

extension TrackexAppUITests {
    /// A first run through all eight pages (`walkOnboarding`), pairing on Connect, ending on the tab bar.
    func pairAndFinishOnboarding(_ app: XCUIApplication, invite: String, shots: Bool = false) {
        let (typed, seen) = walkOnboarding(app, invite: invite, shots: shots)
        XCTAssertTrue(waitForTab(app, "tab.map", "Map", timeout: 10), "first run ends on the Map tab")
        XCTAssertTrue(typed, "Connect paired by pasting the invitation")
        XCTAssertTrue(seen.isSuperset(of: [1, 2, 3, 4, 5, 6, 8]), "every page was shown (\(seen.sorted()))")
    }

    /// Takes each first-run page shown ("Step N of 8" on `onboarding.progress`) with the pinned actions
    /// (`onboarding.primary`, `onboarding.secondary`) until the tab bar shows or two minutes pass: Tracking is
    /// passed with "Continue anyway", so Location is never asked; Connect pastes the invitation into
    /// `onboarding.invitation`; page 7 settles the zones (none to restore) and skips Health; page 8 allows the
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
            XCTAssertEqual(sample.label, "Try with sample data")
            XCTAssertGreaterThanOrEqual(sample.frame.height, 44)
            XCTAssertEqual(primary.label, "Get started")
            XCTAssertGreaterThanOrEqual(primary.frame.height, 48)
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
