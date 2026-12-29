import SwiftUI
import TrackexCore
import TrackexUI

/// What the coordinator needs of the app, so a test can hold a read of the facts open.
@MainActor
protocol OnboardingHost: AnyObject {
    var router: ShellRouter { get }
    func onboardingFacts() async -> OnboardingFacts
    func finishOnboarding()
}

extension AppModel: OnboardingHost {}

/// Drives `OnboardingFlowState` for the first-run view: reads the live facts, applies each move once (a move
/// names the page it was made on, so a double tap or a late callback is ignored), and saves the page reached.
@MainActor @Observable
final class OnboardingCoordinator {
    private(set) var flow: OnboardingFlowState?
    /// What the page on screen asks of the fixed header; back to the flow's Back on every page change.
    private(set) var header = OnboardingHeaderRequest()
    @ObservationIgnored private let host: any OnboardingHost
    /// First run has ended here: a read that finishes late must not save its page again.
    @ObservationIgnored private var completed = false

    init(host: any OnboardingHost) {
        self.host = host
    }

    /// Resume: the saved page reconciled with the live facts.
    func start() async {
        let facts = await host.onboardingFacts()
        let resumed = OnboardingFlowState(saved: host.router.savedOnboarding, facts: facts)
        // A refresh that finished during the read already set the flow: keep the one that is there.
        guard flow == nil else { return }
        apply(resumed)
    }

    /// New live facts (foreground, a pairing change): only the ceiling applies while running.
    func refreshFacts() async {
        let facts = await host.onboardingFacts()
        // Read the flow after the await: a tap during the read may have moved it.
        guard var next = flow else { return }
        next.update(facts)
        apply(next)
    }

    /// Continue from `page`: the facts are read again first, so Connect moves on only once paired and page 7
    /// only once the zones are settled.
    func advance(from page: OnboardingPageID) async {
        let facts = await host.onboardingFacts()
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
        let facts = await host.onboardingFacts()
        guard var next = flow, next.page == page else { return }
        next.update(facts)
        next.returnToPairing()
        apply(next)
    }

    /// The end of page 8: the Map tab.
    func finish() {
        guard flow?.page == .loading else { return }
        completed = true
        host.finishOnboarding()
    }

    /// A page's report for the header. Only the page on screen counts: the outgoing page, still sliding away,
    /// may report once more as its action finishes.
    func reportHeader(_ request: OnboardingHeaderRequest, from page: OnboardingPageID) {
        guard flow?.page == page else { return }
        header = request
    }

    /// The header's Back: the flow's (where the flow offers it), a sub-step's own, or none.
    var headerBack: (@MainActor () -> Void)? {
        guard let flow else { return nil }
        switch header.back {
        case .flow:
            guard flow.canGoBack else { return nil }
            let page = flow.page
            return { [weak self] in self?.back(from: page) }
        case let .action(action):
            return action
        case .hidden:
            return nil
        }
    }

    private func apply(_ next: OnboardingFlowState) {
        if next.page != flow?.page { header = OnboardingHeaderRequest() }
        flow = next
        // Sample data ends first run without passing through `finish()`, so the router is asked too.
        guard !completed, !host.router.onboardingFinished, host.router.savedOnboarding != next.saved else { return }
        host.router.saveOnboarding(next.saved)
    }
}

/// The first-run flow (docs/design/DESIGN.md, "First run"): eight pages, then the Map tab. Each page is its own
/// view in its own file and builds on `OnboardingPage`; this view picks the page, draws Back and the progress in
/// a header that stays put while the pages slide a full width under it (`OnboardingPageMotion`), offers Back as
/// a swipe from the leading edge too, and turns the page callbacks into flow moves.
struct OnboardingView: View {
    @State private var coordinator: OnboardingCoordinator
    private let model: AppModel
    /// How far the page follows an edge swipe towards Back.
    /// Resets by itself when the system cancels the drag, so a cancelled edge swipe never leaves the page offset.
    @GestureState private var dragOffset: CGFloat = 0
    @State private var pageWidth: CGFloat = 0
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { systemReduceMotion || UITestArguments.reducesMotion }
    private var rightToLeft: Bool { layoutDirection == .rightToLeft }
    /// "Try with Sample Data" on Welcome: the shell's route into sample mode; false when it was refused (the
    /// phone is paired or holds data). Unset, the button does nothing.
    private let onTrySample: (@MainActor () async -> Bool)?

    init(model: AppModel, onTrySample: (@MainActor () async -> Bool)? = nil) {
        self.model = model
        _coordinator = State(initialValue: OnboardingCoordinator(host: model))
        self.onTrySample = onTrySample
    }

    var body: some View {
        // On the system background, where the group boxes of facts show as the system draws them.
        ZStack {
            if let flow = coordinator.flow {
                pager(flow)
            } else {
                ProgressView()
                    .padding(MagraSpace.xl)
                    .magraReadableColumn()
            }
        }
        .task { await coordinator.start() }
        .onChange(of: scenePhase) { _, phase in
            // Back from iOS Settings or the hub: a lost pairing returns to Connect.
            guard phase == .active else { return }
            Task { await coordinator.refreshFacts() }
        }
    }

    private func pager(_ flow: OnboardingFlowState) -> some View {
        let back = coordinator.headerBack
        let busy = coordinator.header.busy
        return VStack(spacing: 0) {
            ZStack {
                page(for: flow)
                    .environment(\.onboardingChrome, chrome(for: flow))
                    .offset(x: dragOffset)
                    // Animates only the start and end of a drag (and a cancelled one settling), not each move.
                    .animation(OnboardingPageMotion.animation(reduceMotion: reduceMotion), value: dragOffset == 0)
                    .id(flow.page)
                    .transition(OnboardingPageMotion.transition(
                        reduceMotion: reduceMotion, rightToLeft: rightToLeft, coordinator: coordinator))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { pageWidth = $0 }
            .overlay(alignment: .leading) {
                if let back, !busy { edgeSwipe(back) }
            }
        }
        .animation(OnboardingPageMotion.animation(reduceMotion: reduceMotion), value: flow.page)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { OnboardingToolbar(progress: flow.progress, back: back, busy: busy) }
    }

    /// Back as a swipe from the leading edge (the left, or the right in a right-to-left language), as in a
    /// navigation stack: the page follows the finger and, once released past the threshold, slides off while the
    /// previous page comes in; short of it, or if the system cancels the drag, it settles back. A thin strip
    /// inside the page margin, so it never takes a tap meant for the page, a scanner's gestures or the keyboard.
    private func edgeSwipe(_ back: @escaping @MainActor () -> Void) -> some View {
        Color.clear
            .frame(width: MagraSpace.l)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: MagraSpace.s, coordinateSpace: .global)
                    .updating($dragOffset) { value, state, _ in
                        guard abs(value.translation.width) > abs(value.translation.height) else { return }
                        state = CGFloat(SetupPageTravel.pageOffset(
                            translation: Double(value.translation.width), rightToLeft: rightToLeft))
                    }
                    .onEnded { value in
                        let completes = abs(value.translation.width) > abs(value.translation.height)
                            && OnboardingPageMotion.swipeCompletes(
                                translation: value.translation.width, predicted: value.predictedEndTranslation.width,
                                width: pageWidth, rightToLeft: rightToLeft)
                        guard completes else { return }
                        withAnimation(OnboardingPageMotion.animation(reduceMotion: reduceMotion)) { back() }
                    })
            .accessibilityHidden(true)
    }

    private func chrome(for flow: OnboardingFlowState) -> OnboardingChrome {
        var chrome = OnboardingChrome(progress: flow.progress)
        let page = flow.page
        let coordinator = coordinator
        chrome.reportHeader = { @MainActor @Sendable request in coordinator.reportHeader(request, from: page) }
        guard flow.canGoBack else { return chrome }
        chrome.back = { @MainActor @Sendable in coordinator.back(from: page) }
        return chrome
    }

    @ViewBuilder private func page(for flow: OnboardingFlowState) -> some View {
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
            OnboardingHealthPage(model: model, zonesOnly: flow.hubDeferred, onContinue: next)
        case .loading:
            OnboardingLoadingPage(model: model, hubDeferred: flow.hubDeferred, onFinish: { coordinator.finish() })
        }
    }
}
