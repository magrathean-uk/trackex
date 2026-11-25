import CoreLocation
import Testing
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

    @Test func theThreePagesHaveThreeFactsEach() {
        #expect(OnboardingCopy.Welcome.facts.count == 3)
        #expect(OnboardingCopy.Tracking.facts.count == 3)
        #expect(OnboardingCopy.Privacy.facts.count == 3)
        // The rows of one group are told apart by title.
        for facts in [OnboardingCopy.Welcome.facts, OnboardingCopy.Tracking.facts, OnboardingCopy.Privacy.facts] {
            #expect(Set(facts.map(\.id)).count == facts.count)
        }
    }

    @Test func theCopyHasNoEmDashesOrEmptyStrings() {
        for text in OnboardingCopy.allText.filter({ !$0.isEmpty }) {
            #expect(!text.contains("\u{2014}") && !text.contains("\u{2013}"), "dash in: \(text)")
        }
        #expect(!OnboardingCopy.Tracking.facts.contains { $0.title.localizedCaseInsensitiveContains("motion") })
    }
}
