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

/// One explanation screen before each prompt.
private struct ExplanationPage: View {
    let symbol: String
    let title: String
    let text: String
    let action: String
    var note: String?
    let perform: () async -> Void
    @State private var busy = false

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: symbol).font(.largeTitle).foregroundStyle(Color.trackexAccent)
            Text(title).font(.title2.bold())
            Text(text).multilineTextAlignment(.center).foregroundStyle(.secondary)
            if let note { Text(note).font(.footnote).foregroundStyle(Color.statusPending).multilineTextAlignment(.center) }
            Spacer()
            Button {
                busy = true
                Task {
                    await perform()
                    busy = false
                }
            } label: {
                Text(action).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(busy)
        }
        .padding()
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
            case nil: ProgressView()
            case .location?: locationPage
            case .motion?:
                ExplanationPage(
                    symbol: "figure.walk", title: "Motion",
                    text: "Motion tells trackex when you start and stop moving, so it records journeys and stays quiet "
                        + "while you are still.",
                    action: "Continue") {
                        _ = await model.permissions.requestMotion()
                        await advance()
                    }
            case .notifications?:
                ExplanationPage(
                    symbol: "bell.badge", title: "Notifications",
                    text: "trackex sends one alert when tracking has stopped while you are moving, so no day is lost. "
                        + "It sends nothing else.",
                    action: "Continue") {
                        _ = await model.permissions.requestNotifications()
                        await model.refreshNotificationAnswer()
                        await advance()
                    }
            case .pairing?:
                PairingView(model: model) { await advance() }
            case .importHistory?:
                importPage
            }
        }
        .task { await start() }
    }

    private var locationPage: some View {
        ExplanationPage(
            symbol: "location.fill", title: "Location, Always",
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
            Button {
                model.finishOnboarding()
            } label: {
                Text("Finish").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .padding()
        }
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
