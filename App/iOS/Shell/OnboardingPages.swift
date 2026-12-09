import SwiftUI
import TrackexCore
import TrackexUI

// Pages 1 to 3 of first run (docs/design/DESIGN.md, "First run"; docs/design/mockups/onboarding.html). The
// type names and initialisers are fixed by B6.0: OnboardingView calls them. The words are in OnboardingCopy.

/// Page 1. "Get Started" is the primary action; "Try with Sample Data" the secondary, which runs `onTrySample`
/// (the shell's route into sample mode, `OnboardingView.onTrySample`). A refusal (false: the phone is paired or
/// already holds data) leaves Welcome showing why.
struct WelcomePage: View {
    /// The hero: the logo alone, centred (no map illustration).
    typealias Hero = WelcomeLogo

    let model: AppModel
    let onContinue: @MainActor () async -> Void
    let onTrySample: @MainActor () async -> Bool
    @State private var sampleRefused = false
    @State private var tryingSample = false

    init(model: AppModel, onContinue: @escaping @MainActor () async -> Void,
         onTrySample: @escaping @MainActor () async -> Bool = { false }) {
        self.model = model
        self.onContinue = onContinue
        self.onTrySample = onTrySample
    }

    var body: some View {
        OnboardingPage(
            title: OnboardingCopy.Welcome.title, message: OnboardingCopy.Welcome.message,
            primary: OnboardingAction(OnboardingCopy.Welcome.primary, perform: onContinue),
            secondary: OnboardingAction(
                OnboardingCopy.Welcome.trySample, identifier: "onboarding.sample", perform: trySample),
            hero: { Hero() },
            content: {
                // A7: what Trackex does, as plain lines on the ground, not raised rows that look like they open.
                OnboardingFeatureList(facts: OnboardingCopy.Welcome.facts)
                if sampleRefused {
                    OnboardingNoteCard(text: model.services.demo.refusal == .watchArmed
                        ? OnboardingCopy.Welcome.sampleRefusedWatch : OnboardingCopy.Welcome.sampleRefused)
                        .accessibilityIdentifier("onboarding.sampleRefused")
                }
            })
    }

    /// A second tap while the first is still asking is ignored, so it never shows a refusal of its own.
    private func trySample() async {
        guard !tryingSample else { return }
        tryingSample = true
        defer { tryingSample = false }
        sampleRefused = !(await onTrySample())
    }
}

/// Page 2: Location, While Using then Always, with Precise Location. "Continue Anyway" is always the secondary
/// action, so the owner is never forced to grant Always (guideline 5.1.1). Motion is never asked.
struct TrackingPage: View {
    let model: AppModel
    let onContinue: @MainActor () async -> Void
    /// What is missing after the answer (see `LocationNote`); nil until Location has been answered short of
    /// Always with Precise Location.
    @State private var blockedMessage: String?
    @Environment(\.scenePhase) private var scenePhase

    init(model: AppModel, onContinue: @escaping @MainActor () async -> Void) {
        self.model = model
        self.onContinue = onContinue
    }

    var body: some View {
        OnboardingPage(
            symbol: blockedMessage == nil ? "location.fill" : "location",
            title: blockedMessage == nil ? OnboardingCopy.Tracking.title : OnboardingCopy.Tracking.blockedTitle,
            message: blockedMessage ?? OnboardingCopy.Tracking.message,
            primary: primary,
            secondary: OnboardingAction(OnboardingCopy.Tracking.secondary, perform: onContinue)) {
                if blockedMessage == nil {
                    OnboardingFactGroup {
                    ForEach(OnboardingCopy.Tracking.facts) { fact in
                        OnboardingFactRow(symbol: fact.symbol, title: fact.title, detail: fact.detail)
                    }
                }
                } else {
                    OnboardingNoteCard(text: OnboardingCopy.Tracking.blockedNote)
                }
            }
            .onChange(of: scenePhase) { _, phase in
                // Back from iOS Settings: go on by itself once Location is Always and precise.
                guard phase == .active, blockedMessage != nil else { return }
                Task { await recheckLocation() }
            }
    }

    private var primary: OnboardingAction {
        if blockedMessage != nil {
            return OnboardingAction(OnboardingCopy.Tracking.openSettings) { PermissionRequester.openSystemSettings() }
        }
        return OnboardingAction(OnboardingCopy.Tracking.primary) {
            if UITestArguments.value(of: UITestArguments.locationRequest) == "denied",
               let denied = LocationSetting(uiTestValue: "off") {
                await recheckLocation(denied)
                return
            }
            _ = await model.permissions.requestLocation()
            model.startTrackingIfAllowed()
            await recheckLocation()
        }
    }

    /// Reads the live setting (the accuracy too, so a Precise Location switched off in Settings is seen), then
    /// goes on when Location is Always and precise, or names what is missing. Nothing is read before an await
    /// and used after it.
    private func recheckLocation(_ setting: LocationSetting? = nil) async {
        switch LocationRecheck.outcome(for: setting ?? PermissionRequester.currentLocationSetting()) {
        case let .blocked(message):
            blockedMessage = message
        case .ask:
            blockedMessage = nil
        case .proceed:
            blockedMessage = nil
            model.startTrackingIfAllowed()
            await onContinue()
        }
    }
}

/// Page 3.
struct PrivacyPage: View {
    let onContinue: @MainActor () async -> Void

    init(onContinue: @escaping @MainActor () async -> Void) {
        self.onContinue = onContinue
    }

    var body: some View {
        OnboardingPage(
            symbol: "lock", title: OnboardingCopy.Privacy.title, message: OnboardingCopy.Privacy.message,
            primary: OnboardingAction(OnboardingCopy.Privacy.primary, perform: onContinue)) {
                OnboardingFactGroup {
                    ForEach(OnboardingCopy.Privacy.facts) { fact in
                        OnboardingFactRow(symbol: fact.symbol, title: fact.title, detail: fact.detail)
                    }
                }
            }
    }
}

// MARK: Location answer

/// What the Tracking page does with the live Location setting after the system prompts or a return from
/// Settings. Pure, so it is tested without CoreLocation.
enum LocationRecheck: Equatable {
    /// Not answered yet: stay and ask.
    case ask
    /// Always with Precise Location: go on.
    case proceed
    /// Answered short of that: the message names the missing permission.
    case blocked(String)

    static func outcome(for setting: LocationSetting) -> LocationRecheck {
        if let note = LocationNote.text(for: setting) { return .blocked(note) }
        return setting.authorisation == .notDetermined ? .ask : .proceed
    }
}

/// The line under "Allow background tracking" when the answer was not Always with Precise Location, named
/// by cause as the map's stop banner names it.
enum LocationNote {
    static func text(for setting: LocationSetting) -> String? {
        // Not answered yet is not a cause here: onboarding is about to ask.
        guard let cause = MapStopCause(setting), cause != .notSetUp else { return nil }
        let fix: String = switch cause {
        case .whileUsing: "In Settings, choose Always and turn on Precise Location"
        case .locationOff: "In Settings, turn Location on, choose Always and turn on Precise Location"
        case .preciseOff: "In Settings, turn Precise Location on"
        case .notSetUp, .paused: ""
        }
        return "\(cause.message). \(fix)."
    }
}

// MARK: Pieces

/// A plain raised card with one line of text (the Tracking page's reassurance after a partial answer).
private struct OnboardingNoteCard: View {
    let text: String

    var body: some View {
        Text(text)
            .font(MagraType.label)
            .foregroundStyle(MagraColor.text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(MagraSpace.m)
            .background(MagraColor.card, in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
    }
}

/// The Welcome hero: the Trackex logo (the app icon's artwork), centred and on its own. Decorative: the title
/// that follows names the app.
struct WelcomeLogo: View {
    /// The asset: the app icon's artwork, sized for `maximumSide` at 3x.
    static let assetName = "TrackexBrand"

    @ScaledMetric(relativeTo: .largeTitle) private var side: CGFloat = 112

    /// The icon's own corner, as a fraction of its side.
    private static let corner: CGFloat = 0.22
    /// Large text sizes grow the logo only so far, leaving the room to the words.
    private static let maximumSide: CGFloat = 160

    var body: some View {
        let side = min(side, Self.maximumSide)
        Image(Self.assetName)
            .resizable()
            .interpolation(.high)
            .frame(width: side, height: side)
            // magra-allow: radius the app icon's own mask, a fraction of its side; not a card.
            .clipShape(RoundedRectangle(cornerRadius: side * Self.corner, style: .continuous))
            .frame(maxWidth: .infinity)
            .padding(.vertical, MagraSpace.l)
            .accessibilityHidden(true)
    }
}

/// Welcome's three lines about the app (A7): glyph and words on the ground, no card, hairline or row height that
/// would read as a list to tap. VoiceOver reads each line as plain text.
struct OnboardingFeatureList: View {
    let facts: [OnboardingFactCopy]

    var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.m) {
            ForEach(facts) { fact in
                Label {
                    Text(fact.title)
                        .font(MagraType.body)
                        .foregroundStyle(MagraColor.text)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    // One column width for every glyph, so the three lines start at the same edge.
                    Image(systemName: fact.symbol)
                        .foregroundStyle(MagraColor.text2)
                        .frame(minWidth: MagraSpace.xl)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, MagraSpace.s)
    }
}
