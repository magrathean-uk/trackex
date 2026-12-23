import Foundation

/// The eight setup pages of first run, in order (docs/design/DESIGN.md, "First run"). The Map tab is page
/// nine: `ShellRoute.main`, reached through `AppModel.finishOnboarding()`. Raw values are the page numbers
/// and are stored as the saved page. Privacy is page 2, before the Location request on page 3.
enum OnboardingPageID: Int, CaseIterable, Sendable, Hashable {
    case welcome = 1, privacy, tracking, hubSetup, connect, connectionTest, health, loading
}

/// The live facts the flow reconciles against on launch, on return to the foreground and after each step.
struct OnboardingFacts: Sendable, Equatable {
    /// Location was answered definitely (`LocationSetting.isAnsweredDefinitely`: Always or refused). While Using
    /// is only the first of Apple's two steps, so it does not count.
    var locationAnswered: Bool
    var paired: Bool
    /// False only on a fresh install waiting for its zones (DEC-062); page 7 settles it first.
    var zonesSettled: Bool
    /// `HKHealthStore.isHealthDataAvailable()`.
    var healthAvailable: Bool

    init(locationAnswered: Bool = false, paired: Bool = false, zonesSettled: Bool = false, healthAvailable: Bool = true) {
        self.locationAnswered = locationAnswered
        self.paired = paired
        self.zonesSettled = zonesSettled
        self.healthAvailable = healthAvailable
    }
}

/// The segmented progress: `index` of `count` segments are filled.
struct OnboardingProgress: Sendable, Equatable {
    let index: Int
    let count: Int

    /// One spoken label for the whole indicator.
    var accessibilityLabel: String { "Step \(index) of \(count)" }
}

/// Where first run stands: the page, which way the last move went, and whether the hub was put off with "Set up
/// later". A pure value: the coordinator (`OnboardingView`) feeds it live facts and saves `saved` after every
/// change. Resume takes the saved page, raises it to the floor the live facts prove and caps it at the ceiling
/// they allow; while running only the ceiling applies, so Back still works after pairing.
struct OnboardingFlowState: Sendable, Equatable {
    enum Direction: Sendable, Equatable { case forward, back }

    /// What is persisted between launches (`ShellRouter.savedOnboarding`).
    struct Saved: Sendable, Equatable {
        var page: OnboardingPageID
        var hubDeferred: Bool
        /// Tracking (page 3) was left with Continue, whatever Location answered ("Continue Anyway").
        var trackingPassed = false
    }

    static let pageCount = OnboardingPageID.allCases.count

    private(set) var page: OnboardingPageID
    /// "Set Up Later" on Hub setup or Connect: page 6 is skipped, page 7 only settles the zones (recording waits for
    /// them, hub or no hub) and page 8 is only the notification hand-off before the map, which shows its Pair card.
    private(set) var hubDeferred: Bool
    private(set) var trackingPassed: Bool
    private(set) var facts: OnboardingFacts
    private(set) var direction: Direction = .forward
    /// "Back to pairing" from the connection test: Connect asks for a new invitation although the phone is still
    /// paired. The old pairing stays saved until the new one replaces it, so a passing certificate mismatch never
    /// costs a working pairing. Not saved: a relaunch retests the pairing that is there.
    private(set) var replacingPairing = false

    /// Resume: the saved page (Welcome when none, as on a first launch or an install from before the saved page),
    /// at least the floor the facts prove and at most the ceiling they allow. Location still unanswered and Tracking
    /// never passed (a pairing restored after a reinstall, or leaving sample data): Privacy, which comes before the
    /// request, or Tracking itself when that is the saved page.
    init(saved: Saved?, facts: OnboardingFacts) {
        self.facts = facts
        trackingPassed = saved?.trackingPassed ?? false
        hubDeferred = (saved?.hubDeferred ?? false) && !facts.paired
        if hubDeferred {
            page = Self.deferredPage(facts)
            return
        }
        // A reset saves Welcome explicitly. iOS keeps its Location answer across the reset.
        if saved?.page == .welcome, !facts.paired {
            page = .welcome
            return
        }
        let start = max(saved?.page.rawValue ?? 1, Self.floor(facts).rawValue)
        if !trackingPassed, !facts.locationAnswered, start > OnboardingPageID.tracking.rawValue {
            page = saved?.page == .tracking ? .tracking : .privacy
            return
        }
        page = Self.capped(OnboardingPageID(rawValue: start) ?? .welcome, facts: facts)
        if page == .health, !showsHealthPage { page = .loading }
    }

    var saved: Saved { Saved(page: page, hubDeferred: hubDeferred, trackingPassed: trackingPassed) }

    var progress: OnboardingProgress { OnboardingProgress(index: page.rawValue, count: Self.pageCount) }

    /// Back is offered on pages 2 to 7: Welcome has nothing before it and Loading owns work a Back must not strand.
    var canGoBack: Bool { (OnboardingPageID.privacy.rawValue...OnboardingPageID.health.rawValue).contains(page.rawValue) }

    /// "Set Up Later" is offered on Hub setup and Connect.
    var offersSetUpLater: Bool { page == .hubSetup || page == .connect }

    /// Connect after a successful pairing (Back from the connection test): "Already paired" and Continue, never a
    /// second redemption of the single-use invitation.
    var showsAlreadyPaired: Bool { page == .connect && facts.paired && !replacingPairing }

    /// Page 7 shows while Health can be offered or the zones are still to be settled (the gate applies either way).
    var showsHealthPage: Bool { facts.healthAvailable || !facts.zonesSettled }

    /// The next page, within what the facts allow: Connect stays until paired, page 7 until the zones are settled.
    /// Nothing follows Loading: its end is `AppModel.finishOnboarding()`.
    mutating func advance() {
        if hubDeferred {
            // Page 7 without a hub ends once the zones are settled, at the hand-off.
            guard page == .health, facts.zonesSettled else { return }
            direction = .forward
            page = .loading
            return
        }
        guard page != .loading, var next = OnboardingPageID(rawValue: page.rawValue + 1) else { return }
        if next == .health, !showsHealthPage { next = .loading }
        if page == .tracking { trackingPassed = true }
        direction = .forward
        page = Self.capped(next, facts: facts)
        // Connect moves on only after a pairing (in this mode only a new one offers Continue).
        if page != .connect { replacingPairing = false }
    }

    mutating func goBack() {
        guard canGoBack, let previous = OnboardingPageID(rawValue: page.rawValue - 1) else { return }
        direction = .back
        // The page before the deferred zones is not the connection test: Back takes "Set Up Later" back.
        page = hubDeferred ? .hubSetup : previous
        hubDeferred = false
    }

    /// "Set Up Later" on pages 4 and 5: the places to leave out while they are unanswered, since nothing is recorded
    /// before, then the notification hand-off on page 8.
    mutating func setUpLater() {
        guard offersSetUpLater else { return }
        hubDeferred = true
        direction = .forward
        page = Self.deferredPage(facts)
    }

    private static func deferredPage(_ facts: OnboardingFacts) -> OnboardingPageID {
        facts.zonesSettled ? .loading : .health
    }

    /// "Back to pairing" from the connection test (certificate mismatch): Connect, asking for a new invitation,
    /// while the current pairing stays saved until a new one replaces it.
    mutating func returnToPairing() {
        guard page == .connectionTest || page == .health else { return }
        direction = .back
        page = .connect
        replacingPairing = facts.paired
    }

    /// New live facts while running: only the ceiling applies (a lost pairing returns to Connect).
    mutating func update(_ facts: OnboardingFacts) {
        self.facts = facts
        guard !hubDeferred else { return }
        let capped = Self.capped(page, facts: facts)
        if capped != page {
            direction = .back
            page = capped
        }
    }

    /// The furthest page the facts prove was reached: pairing means pages 1 to 5 were done, a definite Location
    /// answer means page 3 was (a relaunch after While Using alone shows page 3 again).
    static func floor(_ facts: OnboardingFacts) -> OnboardingPageID {
        if facts.paired { return .connectionTest }
        if facts.locationAnswered { return .hubSetup }
        return .welcome
    }

    /// The furthest page the facts allow: the connection test needs a pairing, Loading needs settled zones.
    static func capped(_ page: OnboardingPageID, facts: OnboardingFacts) -> OnboardingPageID {
        if page.rawValue >= OnboardingPageID.connectionTest.rawValue, !facts.paired { return .connect }
        if page == .loading, !facts.zonesSettled { return .health }
        return page
    }
}
