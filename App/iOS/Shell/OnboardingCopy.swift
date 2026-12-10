import Foundation

// The words of first-run pages 1 to 3, copied from docs/design/mockups/onboarding.js. UK English, hyphens, no
// emojis. Kept apart from the views so a wording change is one edit and the copy can be checked in a unit test.

/// One fact row: an optional SF Symbol name (none where it would repeat the page's hero), a title and an
/// optional detail line.
struct OnboardingFactCopy: Identifiable, Equatable, Sendable {
    let symbol: String?
    let title: String
    let detail: String?

    var id: String { title }

    init(_ symbol: String?, _ title: String, _ detail: String? = nil) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
    }
}

enum OnboardingCopy {
    /// Page 1.
    enum Welcome {
        static let title = "Welcome to Trackex"
        static let message: String? = nil
        static let primary = "Get Started"
        static let trySample = "Try with Sample Data"
        static let sampleRefused = "Sample data is only for a new phone. This one is paired or already holds history."
        static let sampleRefusedWatch = "Your Apple Watch is set to record. Stop tracking on the watch, then try again."
    }

    /// Page 2, and its state after a Location answer short of Always with Precise Location.
    enum Tracking {
        static let title = "Location access"
        static let message: String? = nil
        static let primary = "Allow Location"
        static let secondary = "Continue Anyway"
        static let openSettings = "Open Settings"
        static let facts = [
            OnboardingFactCopy(nil, "Choose While Using, then Always", "Keep Precise Location on."),
            OnboardingFactCopy(nil, "Apple Watch", "Records when your iPhone is left behind.")
        ]
        /// The state after the answer: what is missing is named in the message under this title.
        static let blockedTitle = "Allow background tracking"
    }

    /// Page 3.
    enum Privacy {
        static let title = "Privacy"
        static let message = "Your iPhone sends route history to a hub you run."
        static let primary = "Continue"
        static let facts = [
            OnboardingFactCopy("person.crop.circle.badge.xmark", "No account or analytics"),
            OnboardingFactCopy("icloud", "Zones can sync through iCloud Keychain")
        ]
    }

    /// Every string above, for the checks on dashes.
    static var allText: [String] {
        let pages: [[String]] = [
            [Welcome.title, Welcome.primary, Welcome.trySample],
            [Tracking.title, Tracking.primary, Tracking.secondary, Tracking.openSettings, Tracking.blockedTitle],
            [Privacy.title, Privacy.message, Privacy.primary]
        ]
        let facts = Tracking.facts + Privacy.facts
        return pages.flatMap { $0 } + facts.flatMap { [$0.title, $0.detail ?? ""] }
    }
}
