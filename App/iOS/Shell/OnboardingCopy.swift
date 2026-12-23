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
        /// Before the system prompt: the button here is not the permission, so it says what comes next (#289).
        static let message: String? = "Next, iOS asks whether Trackex may use your location. "
            + "Continue Anyway skips the question and leaves tracking off."
        static let primary = "Continue"
        static let secondary = "Continue Anyway"
        /// Under the missing permission: deferring is allowed, and what it costs is said.
        static let deferNote = "You can carry on now. Trackex will not record your routes until this is changed."
        /// Back from Settings with nothing changed, said before the missing permission is named again.
        static let unchanged = "Nothing has changed yet."
        static let openSettings = "Open Settings"
        static let facts = [
            OnboardingFactCopy(nil, "Choose While Using, then Always", "Keep Precise Location on."),
            OnboardingFactCopy(nil, "Apple Watch", "Records when your iPhone is left behind.")
        ]
        /// The state after the answer: what is missing is named in the message under this title.
        static let blockedTitle = "Allow background tracking"
    }

    /// The stop-alert hand-off at the end of first run.
    enum Notifications {
        static let title = "Alert when tracking stops"
        static let message = "Next, iOS asks whether Trackex may send alerts. They tell you if recording stops."
        static let primary = "Continue"
        static let secondary = "Not Now"
    }

    /// Page 2.
    enum Privacy {
        static let title = "Privacy"
        static let message = "Your iPhone sends route history to a hub you run."
        static let primary = "Continue"
        static let privacyNotice = "Read the Privacy Notice"
        static let facts = [
            OnboardingFactCopy("person.crop.circle.badge.xmark", "No Trackex account"),
            OnboardingFactCopy("icloud", "Zones can sync through iCloud Keychain"),
            OnboardingFactCopy(
                "chart.bar", "Anonymous crash reports and usage counts go to Magrathean",
                "Never your location or routes.")
        ]
    }

    /// The one-time note for people who updated, who never see the Privacy page (`TelemetryNotice`).
    enum UpdateNotice {
        static let title = "Crash reports and usage counts"
        static let message = "From version 2027.1.0 the iPhone app sends anonymous crash reports and daily usage counts "
            + "to Magrathean's own servers. They never include your location, routes or zones, and there is no "
            + "setting for them."
        static let dismiss = "OK"
    }

    /// Every string above, for the checks on dashes.
    static var allText: [String] {
        let pages: [[String]] = [
            [Welcome.title, Welcome.primary, Welcome.trySample],
            [Tracking.title, Tracking.message ?? "", Tracking.primary, Tracking.secondary, Tracking.openSettings,
             Tracking.blockedTitle, Tracking.deferNote, Tracking.unchanged],
            [Notifications.title, Notifications.message, Notifications.primary, Notifications.secondary],
            [Privacy.title, Privacy.message, Privacy.primary, Privacy.privacyNotice],
            [UpdateNotice.title, UpdateNotice.message, UpdateNotice.dismiss]
        ]
        let facts = Tracking.facts + Privacy.facts
        return pages.flatMap { $0 } + facts.flatMap { [$0.title, $0.detail ?? ""] }
    }
}
