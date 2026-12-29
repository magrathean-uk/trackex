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

    @MainActor @Test func welcomeShowsTheLogoAloneAndNoMap() {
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

    /// Listed here so that an empty string is seen: only an absent optional field is left out.
    @Test func theCopyHasNoEmDashesOrEmptyStrings() {
        typealias Copy = OnboardingCopy
        let required: [String] = [
            Copy.Welcome.title, Copy.Welcome.primary, Copy.Welcome.trySample, Copy.Welcome.sampleRefused,
            Copy.Welcome.sampleRefusedWatch,
            Copy.Tracking.title, Copy.Tracking.primary, Copy.Tracking.secondary, Copy.Tracking.openSettings,
            Copy.Tracking.blockedTitle, Copy.Tracking.deferNote, Copy.Tracking.unchanged,
            Copy.Notifications.title, Copy.Notifications.message, Copy.Notifications.primary, Copy.Notifications.secondary,
            Copy.Privacy.title, Copy.Privacy.message, Copy.Privacy.primary, Copy.Privacy.privacyNotice
        ]
        let facts = Copy.Tracking.facts + Copy.Privacy.facts
        let optional = [Copy.Welcome.message, Copy.Tracking.message].compactMap { $0 } + facts.compactMap(\.detail)
        let all = required + facts.map(\.title) + optional
        for (index, text) in all.enumerated() {
            #expect(!text.isEmpty, "string \(index) is empty")
            #expect(!text.contains("\u{2014}") && !text.contains("\u{2013}"), "dash in: \(text)")
        }
        // The shared list holds exactly these, the refusals included: a string in one must be in the other.
        #expect(Set(Copy.allText) == Set(all))
        #expect(Copy.allText.count == all.count)
        #expect(!Copy.Tracking.facts.contains { $0.title.localizedCaseInsensitiveContains("motion") })
    }

    /// The privacy statements word for word: each destination and the account claim.
    @Test func thePrivacyPageNamesEachDestinationAndNoAccount() {
        #expect(OnboardingCopy.Privacy.message == "Your iPhone sends route history to a hub you run.")
        #expect(OnboardingCopy.Privacy.facts.map(\.title) == [
            "No Trackex account",
            "Zones can sync through iCloud Keychain",
            "Anonymous crash reports and usage counts go to Magrathean"
        ])
        #expect(OnboardingCopy.Privacy.facts.map(\.detail) == [nil, nil, "Never your location or routes."])
    }

    /// The wait throws on cancellation, as `Task.sleep` does.
    @MainActor @Test func aCancelledWaitDoesNotFocusTheHeading() async {
        let focused = Locked<[String]>([])
        let task = Task {
            await OnboardingHeadingFocus.request(
                after: { try await Task.sleep(for: .seconds(60)) }, focus: { focused.mutate { $0.append("old") } })
        }
        task.cancel()
        await task.value
        #expect(focused.value.isEmpty)
    }

    /// Cancelled after the wait ran out, before the focus.
    @MainActor @Test func aCancellationAfterTheWaitDoesNotFocusTheHeading() async {
        let focused = Locked<[String]>([])
        let task = Task {
            await OnboardingHeadingFocus.request(after: {}, focus: { focused.mutate { $0.append("old") } })
        }
        task.cancel()
        await task.value
        #expect(focused.value.isEmpty)
    }

    /// As `.task(id: title)` does: each new title cancels the one before, and leaving the page cancels the last.
    @MainActor @Test func onlyTheLastMountedHeadingAsksForFocus() async {
        let focused = Locked<[String]>([])
        func heading(_ title: String) -> Task<Void, Never> {
            Task {
                await OnboardingHeadingFocus.request(
                    after: { try await Task.sleep(for: .milliseconds(20)) }, focus: { focused.mutate { $0.append(title) } })
            }
        }
        let first = heading("first")
        first.cancel()
        let second = heading("second")
        second.cancel()
        let last = heading("last")
        for task in [first, second, last] { await task.value }
        #expect(focused.value == ["last"])
        let left = heading("left")
        left.cancel()
        await left.value
        #expect(focused.value == ["last"])
    }
}
