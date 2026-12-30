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

    @Test func anUnansweredLocationStaysAndAsks() {
        #expect(outcome(.notDetermined) == .ask)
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
}
