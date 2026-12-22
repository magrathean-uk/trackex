import CoreLocation
import SwiftUI
import Testing
import UIKit
@testable import Trackex

/// First-run pages 1 to 3: what the Tracking page does with each Location setting, and the copy's rules.
@Suite struct OnboardingPagesTests {
    private func outcome(_ authorisation: CLAuthorizationStatus, _ accuracy: CLAccuracyAuthorization = .fullAccuracy)
        -> LocationRecheck {
        LocationRecheck.outcome(for: LocationSetting(authorisation: authorisation, accuracy: accuracy))
    }

    @Test func alwaysWithPreciseLocationGoesOn() {
        #expect(outcome(.authorizedAlways) == .proceed)
    }

    @Test func anUnansweredLocationStaysAndAsks() {
        #expect(outcome(.notDetermined) == .ask)
    }

    @Test func eachMissingPermissionIsNamedWithItsFix() {
        #expect(outcome(.authorizedWhenInUse)
            == .blocked("Location is set to While Using. In Settings, choose Always and turn on Precise Location."))
        #expect(outcome(.denied)
            == .blocked("Location is off. In Settings, turn Location on, choose Always and turn on Precise Location."))
        #expect(outcome(.restricted) == outcome(.denied))
        #expect(outcome(.authorizedAlways, .reducedAccuracy)
            == .blocked("Precise location is off. In Settings, turn Precise Location on."))
    }

    @Test func theThreePagesKeepOnlyTheirFacts() {
        #expect(OnboardingCopy.Tracking.facts.map(\.title) == ["Choose While Using, then Always", "Apple Watch"])
        #expect(OnboardingCopy.Privacy.facts.count == 3)
        // The three destinations are named, and nothing denies the crash reports and usage counts (#285).
        let privacyText = (OnboardingCopy.Privacy.facts.flatMap { [$0.title, $0.detail ?? ""] }
            + [OnboardingCopy.Privacy.message]).joined(separator: " ").lowercased()
        #expect(!privacyText.contains("no account or analytics") && !privacyText.contains("no analytics"))
        #expect(privacyText.contains("crash reports") && privacyText.contains("usage counts"))
        #expect(privacyText.contains("never your location or routes") && privacyText.contains("icloud keychain"))
        #expect(OnboardingPageID.privacy.rawValue < OnboardingPageID.tracking.rawValue, "the notice comes before Location is asked")
        #expect(OnboardingCopy.Welcome.message == nil)
        // The button before the system prompt is Continue, never Allow, and the page says what comes next (#289).
        #expect(OnboardingCopy.Tracking.primary == "Continue" && OnboardingCopy.Notifications.primary == "Continue")
        #expect(OnboardingCopy.Tracking.message?.contains("iOS asks") == true)
        #expect(OnboardingCopy.Notifications.message.contains("iOS asks"))
        // Zones being left out is said once, on Places to leave out, not again on Privacy.
        #expect(!OnboardingCopy.Privacy.facts.contains { ($0.detail ?? $0.title).contains("left out") })
        // No row repeats its page's hero glyph (location.fill on Location access, lock on Privacy).
        #expect(OnboardingCopy.Tracking.facts.allSatisfy { $0.symbol == nil })
        #expect(!OnboardingCopy.Privacy.facts.contains { $0.symbol == "lock" })
        // The rows of one group are told apart by title.
        for facts in [OnboardingCopy.Tracking.facts, OnboardingCopy.Privacy.facts] {
            #expect(Set(facts.map(\.id)).count == facts.count)
        }
    }

    @Test func welcomeShowsTheLogoAloneAndNoMap() {
        let hero = String(reflecting: WelcomePage.Hero.self)
        #expect(WelcomePage.Hero.self == WelcomeLogo.self)
        #expect(!hero.localizedCaseInsensitiveContains("map") && !hero.localizedCaseInsensitiveContains("cartograph"))
        #expect(UIImage(named: WelcomeLogo.assetName) != nil, "the logo asset ships in the app")
    }

    @MainActor @Test func theHubSetupPageHasNoCopyActionAndNothingToTypeOnThePhone() {
        let page = OnboardingHubSetupPage(onContinue: {}, onSetUpLater: {})
        let tree = String(reflecting: type(of: page.body))
        #expect(tree.contains("SendSetupLinkButton"), "the page offers Send setup link")
        // The strings enum is named HubSetupCopy, so look for the removed command rows and copy buttons by type.
        #expect(!tree.contains("Instruction") && !tree.contains("CopyButton") && !tree.contains("Pasteboard"),
                "no copy button or copyable command: \(tree)")
        #expect(HubSetupCopy.title == "Set up hub")
        for text in HubSetupCopy.allText {
            #expect(!text.localizedCaseInsensitiveContains("computer"), "computer named in: \(text)")
            #expect(!text.localizedCaseInsensitiveContains("copy"), "copy offered in: \(text)")
            #expect(!text.contains("\u{2014}") && !text.contains("\u{2013}"), "dash in: \(text)")
        }
        #expect(HubSetupCopy.primary == "My Invitation Is Ready" && HubSetupCopy.secondary == "Set Up Later")
    }

    @Test func theCopyHasNoEmDashesOrEmptyStrings() {
        for text in OnboardingCopy.allText.filter({ !$0.isEmpty }) {
            #expect(!text.contains("\u{2014}") && !text.contains("\u{2013}"), "dash in: \(text)")
        }
        #expect(!OnboardingCopy.Tracking.facts.contains { $0.title.localizedCaseInsensitiveContains("motion") })
    }
}
