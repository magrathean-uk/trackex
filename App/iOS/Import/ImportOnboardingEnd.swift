import TrackexImport

/// A loading source that also says how the Health import ended. Beside `OnboardingLoadingSource` and not in it, so a
/// source that cannot tell stays valid.
@MainActor
protocol OnboardingHealthEndSource: AnyObject {
    /// How the latest Health import ended or that none started; nil while nothing is known.
    var healthImportEnd: HealthImportEnd? { get }
}

extension AppModel: OnboardingHealthEndSource {
    var healthImportEnd: HealthImportEnd? { healthImport.healthEnd }
}

extension HealthImportEnd {
    /// The import has not been done and comes by itself later.
    var waits: Bool {
        switch self {
        case .waitsForUnlock, .heldBack: true
        case .imported, .failed, .notStarted: false
        }
    }

    /// What page 8 says when the routes are not in; nil when they are.
    var onboardingText: String? {
        switch self {
        case .imported: nil
        case .waitsForUnlock: "Continues when the phone is unlocked"
        case .heldBack: "Continues later. Settings > Import Health says what it waits for."
        case .failed, .notStarted: "No routes were imported. You can import them in Settings > Import Health."
        }
    }
}
