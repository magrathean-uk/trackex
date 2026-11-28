import Foundation

// The words of first-run pages 1 to 3, copied from docs/design/mockups/onboarding.js. UK English, hyphens, no
// emojis. Kept apart from the views so a wording change is one edit and the copy can be checked in a unit test.

/// One fact row: an SF Symbol name, a title and an optional detail line.
struct OnboardingFactCopy: Identifiable, Equatable, Sendable {
    let symbol: String
    let title: String
    let detail: String?

    var id: String { title }

    init(_ symbol: String, _ title: String, _ detail: String? = nil) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
    }
}

enum OnboardingCopy {
    /// Page 1.
    enum Welcome {
        static let title = "Welcome to Trackex"
        static let message = "See where you have been, from the streets you walk to the roads you travel."
        static let primary = "Get started"
        static let trySample = "Try with sample data"
        static let sampleRefused = "Sample data is only for a new phone. This one is paired or already holds history."
        static let sampleRefusedWatch = "Your Apple Watch is set to record. Stop tracking on the watch, then try again."
        static let facts = [
            OnboardingFactCopy("map", "A map of your routes"),
            OnboardingFactCopy("speedometer", "Distance and speed by day"),
            OnboardingFactCopy("server.rack", "History on your own hub")
        ]
    }

    /// Page 2, and its state after a Location answer short of Always with Precise Location.
    enum Tracking {
        static let title = "Track your movement"
        static let message = "Trackex records your location and speed as you move, even with your iPhone locked."
        static let primary = "Allow location"
        static let secondary = "Continue anyway"
        static let openSettings = "Open Settings"
        static let facts = [
            OnboardingFactCopy(
                "location", "Background location", "Choose While Using first, then Always. Keep Precise Location on."),
            OnboardingFactCopy("applewatch", "Apple Watch", "Your watch can record when you leave your phone behind."),
            OnboardingFactCopy("heart.fill", "Apple Health", "You can import routes from past workouts later.")
        ]
        /// The state after the answer: what is missing is named in the message under this title.
        static let blockedTitle = "Allow background tracking"
        static let blockedNote = "You can explore your map with your current settings."
    }

    /// Page 3.
    enum Privacy {
        static let title = "Your history is yours"
        static let message = "Your iPhone sends route history to a hub that you run. Only you choose where it lives."
        static let primary = "Continue"
        static let facts = [
            OnboardingFactCopy(
                "server.rack", "Your own storage", "Trackex has no account to create and collects no analytics."),
            OnboardingFactCopy("circle.dashed", "Places to leave out", "Exclude places such as home before importing."),
            OnboardingFactCopy("lock", "Zone backup", "Your zone circles can sync through iCloud Keychain.")
        ]
    }

    /// Every string above, for the checks on dashes.
    static var allText: [String] {
        let pages: [[String]] = [
            [Welcome.title, Welcome.message, Welcome.primary, Welcome.trySample],
            [Tracking.title, Tracking.message, Tracking.primary, Tracking.secondary, Tracking.openSettings,
             Tracking.blockedTitle, Tracking.blockedNote],
            [Privacy.title, Privacy.message, Privacy.primary]
        ]
        let facts = Welcome.facts + Tracking.facts + Privacy.facts
        return pages.flatMap { $0 } + facts.flatMap { [$0.title, $0.detail ?? ""] }
    }
}
