import SwiftUI
import TrackexCore
import TrackexUI

/// Drives `OnboardingFlowState` for the first-run view: reads the live facts, applies each move once (a move
/// names the page it was made on, so a double tap or a late callback is ignored), and saves the page reached.
@MainActor @Observable
final class OnboardingCoordinator {
    private(set) var flow: OnboardingFlowState?
    @ObservationIgnored let model: AppModel

    init(model: AppModel) {
        self.model = model
    }

    /// Resume: the saved page reconciled with the live facts.
    func start() async {
        let facts = await model.onboardingFacts()
        let resumed = OnboardingFlowState(saved: model.router.savedOnboarding, facts: facts)
        // A refresh that finished during the read already set the flow: keep the one that is there.
        guard flow == nil else { return }
        apply(resumed)
    }

    /// New live facts (foreground, a pairing change): only the ceiling applies while running.
    func refreshFacts() async {
        let facts = await model.onboardingFacts()
        // Read the flow after the await: a tap during the read may have moved it.
        guard var next = flow else { return }
        next.update(facts)
        apply(next)
    }

    /// Continue from `page`: the facts are read again first, so Connect moves on only once paired and page 7
    /// only once the zones are settled.
    func advance(from page: OnboardingPageID) async {
        let facts = await model.onboardingFacts()
        guard var next = flow, next.page == page else { return }
        next.update(facts)
        guard next.page == page else { return apply(next) }
        next.advance()
        apply(next)
    }

    func back(from page: OnboardingPageID) {
        guard var next = flow, next.page == page else { return }
        next.goBack()
        apply(next)
    }

    func setUpLater(from page: OnboardingPageID) {
        guard var next = flow, next.page == page else { return }
        next.setUpLater()
        apply(next)
    }

    /// "Back to pairing" (certificate mismatch): Connect, to pair again. Nothing is removed: the saved pairing
    /// stays until a new pairing replaces it, so a mismatch that passes costs nothing.
    func returnToPairing(from page: OnboardingPageID) async {
        let facts = await model.onboardingFacts()
        guard var next = flow, next.page == page else { return }
        next.update(facts)
        next.returnToPairing()
        apply(next)
    }

    /// The end of page 8: the Map tab.
    func finish() {
        guard flow?.page == .loading else { return }
        model.finishOnboarding()
    }

    private func apply(_ next: OnboardingFlowState) {
        flow = next
        model.router.saveOnboarding(next.saved)
    }
}

/// The first-run flow (docs/design/DESIGN.md, "First run"): eight pages, then the Map tab. Each page is its own
/// view in its own file and builds on `OnboardingPage`; this view picks the page, supplies the progress and
/// Back through `\.onboardingChrome`, and turns the page callbacks into flow moves.
struct OnboardingView: View {
    @State private var coordinator: OnboardingCoordinator
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// "Try with sample data" on Welcome: the shell's route into sample mode; false when it was refused (the
    /// phone is paired or holds data). Unset, the button does nothing.
    private let onTrySample: (@MainActor () async -> Bool)?

    init(model: AppModel, onTrySample: (@MainActor () async -> Bool)? = nil) {
        _coordinator = State(initialValue: OnboardingCoordinator(model: model))
        self.onTrySample = onTrySample
    }

    var body: some View {
        ZStack {
            Color.surfaceBase.ignoresSafeArea()
            if let flow = coordinator.flow {
                page(for: flow)
                    .id(flow.page)
                    .transition(.onboardingPage(flow.direction, reduceMotion: reduceMotion))
                    .environment(\.onboardingChrome, chrome(for: flow))
            } else {
                ProgressView().tint(Color.trackexAccent)
            }
        }
        .animation(TTMotion.animation(TTMotion.swapCurve, reduceMotion: reduceMotion), value: coordinator.flow?.page)
        .task { await coordinator.start() }
        .onChange(of: scenePhase) { _, phase in
            // Back from iOS Settings or the hub: a lost pairing returns to Connect.
            guard phase == .active else { return }
            Task { await coordinator.refreshFacts() }
        }
    }

    private func chrome(for flow: OnboardingFlowState) -> OnboardingChrome {
        var chrome = OnboardingChrome(progress: flow.progress)
        guard flow.canGoBack else { return chrome }
        let page = flow.page
        let coordinator = coordinator
        chrome.back = { @MainActor @Sendable in coordinator.back(from: page) }
        return chrome
    }

    @ViewBuilder private func page(for flow: OnboardingFlowState) -> some View {
        let model = coordinator.model
        let coordinator = coordinator
        let page = flow.page
        let next: @MainActor () async -> Void = { await coordinator.advance(from: page) }
        let later: @MainActor () async -> Void = { coordinator.setUpLater(from: page) }
        switch page {
        case .welcome:
            WelcomePage(model: model, onContinue: next, onTrySample: { await onTrySample?() ?? false })
        case .tracking:
            TrackingPage(model: model, onContinue: next)
        case .privacy:
            PrivacyPage(onContinue: next)
        case .hubSetup:
            OnboardingHubSetupPage(onContinue: next, onSetUpLater: later)
        case .connect:
            OnboardingConnectPage(
                model: model, alreadyPaired: flow.showsAlreadyPaired, onContinue: next, onSetUpLater: later)
        case .connectionTest:
            OnboardingConnectionTestPage(
                model: model, onContinue: next, onBackToPairing: { await coordinator.returnToPairing(from: page) })
        case .health:
            OnboardingHealthPage(model: model, onContinue: next)
        case .loading:
            OnboardingLoadingPage(model: model, hubDeferred: flow.hubDeferred, onFinish: { coordinator.finish() })
        }
    }
}
