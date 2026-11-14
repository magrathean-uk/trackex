import SwiftUI
import TrackexCore
import TrackexUI

/// The first-run steps, in the order they are shown.
enum OnboardingStep: Int, CaseIterable, Sendable {
    case location, motion, notifications, pairing, importHistory

    /// The first step still to do: permissions not asked yet, pairing while unpaired, and always the
    /// `ImportFeature` step at the end.
    static func first(facts: PermissionFacts, paired: Bool) -> OnboardingStep {
        allCases.first { !$0.isDone(facts: facts, paired: paired) } ?? .importHistory
    }

    /// The step after this one that is still to do.
    func next(facts: PermissionFacts, paired: Bool) -> OnboardingStep {
        Self.allCases.first { $0.rawValue > rawValue && !$0.isDone(facts: facts, paired: paired) } ?? .importHistory
    }

    func isDone(facts: PermissionFacts, paired: Bool) -> Bool {
        switch self {
        case .location: facts.location != .notAsked
        case .motion: facts.motion != .notAsked
        case .notifications: facts.notifications != .notAsked
        case .pairing: paired
        case .importHistory: false
        }
    }
}

/// The capsule buttons of the secondary screens (docs/design/mockups/screens.html): the accent capsule for
/// the one primary action and the `surfaceControl` capsule for secondary ones such as Paste and Scan.
struct CapsuleButtonStyle: ButtonStyle {
    enum Kind { case accent, control }

    let kind: Kind
    let height: CGFloat
    @Environment(\.isEnabled) private var isEnabled

    init(kind: Kind = .accent, height: CGFloat = TTLayout.buttonHeight) {
        self.kind = kind
        self.height = height
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(TTType.bodyEmphasized)
            .foregroundStyle(kind == .accent ? Color.onFill : Color.textPrimary)
            .frame(maxWidth: .infinity, minHeight: height)
            .background(kind == .accent ? Color.trackexAccent : Color.surfaceControl, in: Capsule())
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? TTOpacity.activeControl : 1) : TTOpacity.reference)
    }
}

/// The large step glyph in a soft accent tile.
struct OnboardingGlyph: View {
    let symbol: String

    private static let tile: CGFloat = 96
    private static let tileRadius: CGFloat = 28

    var body: some View {
        Image(systemName: symbol)
            .font(TTType.heroSymbol)
            .imageScale(.large)
            .foregroundStyle(Color.trackexAccent)
            .frame(width: Self.tile, height: Self.tile)
            .background(
                Color.trackexAccent.opacity(TTOpacity.tint),
                in: RoundedRectangle(cornerRadius: Self.tileRadius, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}

/// The page dots at the bottom of each onboarding step.
struct OnboardingDots: View {
    let step: OnboardingStep

    private static let dot: CGFloat = 7

    var body: some View {
        HStack(spacing: TTSpace.s) {
            ForEach(OnboardingStep.allCases, id: \.self) { item in
                Circle()
                    .fill(item == step ? Color.trackexAccent : Color.surfaceControl)
                    .frame(width: Self.dot, height: Self.dot)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(step.rawValue + 1) of \(OnboardingStep.allCases.count)")
    }
}

/// One explanation screen before each prompt.
private struct ExplanationPage: View {
    let step: OnboardingStep
    let symbol: String
    let title: String
    let text: String
    let action: String
    var note: String?
    let perform: () async -> Void
    @State private var busy = false

    var body: some View {
        VStack(spacing: TTSpace.l) {
            Spacer()
            OnboardingGlyph(symbol: symbol)
                .padding(.bottom, TTSpace.m)
            Text(title)
                .font(TTType.pageTitle)
                .foregroundStyle(Color.textPrimary)
                .multilineTextAlignment(.center)
            Text(text)
                .font(TTType.bodyText)
                .foregroundStyle(Color.textSecondary)
                .multilineTextAlignment(.center)
            if let note {
                Text(note)
                    .font(TTType.footnote)
                    .foregroundStyle(Color.statusPending)
                    .multilineTextAlignment(.center)
            }
            Spacer()
            Button {
                busy = true
                Task {
                    await perform()
                    busy = false
                }
            } label: {
                Text(action)
            }
            .buttonStyle(CapsuleButtonStyle())
            .disabled(busy)
            OnboardingDots(step: step)
        }
        .padding(.horizontal, TTSpace.screenPadding * 2)
        .padding(.bottom, TTSpace.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.surfaceBase)
    }
}

/// The first-run flow: Location (Always), Motion, notifications, pairing, then the `ImportFeature`
/// onboarding step; each permission is asked after its own explanation screen.
struct OnboardingView: View {
    let model: AppModel
    @State private var step: OnboardingStep?
    @State private var locationNote: String?

    var body: some View {
        Group {
            switch step {
            case nil: ProgressView().tint(Color.trackexAccent)
            case .location?: locationPage
            case .motion?:
                ExplanationPage(
                    step: .motion, symbol: "figure.walk.motion", title: "Motion",
                    text: "Motion tells trackex when you start and stop moving, so it records journeys and stays quiet "
                        + "while you are still.",
                    action: "Continue") {
                        _ = await model.permissions.requestMotion()
                        await advance()
                    }
            case .notifications?:
                ExplanationPage(
                    step: .notifications, symbol: "bell.badge.fill", title: "Notifications",
                    text: "trackex sends one alert when tracking has stopped while you are moving, so no day is lost. "
                        + "It sends nothing else.",
                    action: "Continue") {
                        _ = await model.permissions.requestNotifications()
                        await model.refreshNotificationAnswer()
                        await advance()
                    }
            case .pairing?:
                PairingView(model: model) { await advance() }
                    .safeAreaInset(edge: .bottom) {
                        OnboardingDots(step: .pairing)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, TTSpace.s)
                            .background(Color.surfaceBase)
                    }
            case .importHistory?:
                importPage
            }
        }
        .task { await start() }
    }

    private var locationPage: some View {
        ExplanationPage(
            step: .location, symbol: "location.fill", title: "Location, Always",
            text: "trackex records where you go in the background, all day. Choose Always and keep Precise Location on; "
                + "nothing is recorded inside your excluded zones.",
            action: locationNote == nil ? "Continue" : "Continue anyway", note: locationNote) {
                if locationNote != nil {
                    await advance()
                    return
                }
                let answer = await model.permissions.requestLocation()
                model.startTrackingIfAllowed()
                if answer == .granted {
                    await advance()
                } else {
                    locationNote = "Location is not set to Always with Precise Location. Change it in Settings, or continue "
                        + "and trackex will remind you."
                }
            }
    }

    private var importPage: some View {
        VStack(spacing: 0) {
            FeatureHost.entry(ImportFeature.self, model.environment)
            VStack(spacing: TTSpace.l) {
                Button {
                    model.finishOnboarding()
                } label: {
                    Text("Finish")
                }
                .buttonStyle(CapsuleButtonStyle())
                OnboardingDots(step: .importHistory)
            }
            .padding(.horizontal, TTSpace.screenPadding)
            .padding(.vertical, TTSpace.l)
        }
        .background(Color.surfaceBase)
    }

    private func start() async {
        let facts = await model.permissions.facts()
        step = OnboardingStep.first(facts: facts, paired: await model.isPaired())
    }

    private func advance() async {
        let facts = await model.permissions.facts()
        let paired = await model.isPaired()
        step = (step ?? .location).next(facts: facts, paired: paired)
    }
}
