import SwiftUI
import TrackexCore
import TrackexUI

// The shared first-run page (docs/design/DESIGN.md, "First run"; docs/design/mockups/onboarding.html): Back and
// the segmented progress in the safe top inset; the hero tile, title, body and grouped content scrolling
// together; the system's prominent glass button and a borderless secondary action in a bar pinned above the
// home indicator, with the scroll edge effect under them. Every page
// file builds its screen from `OnboardingPage` and the small pieces below; the coordinator (`OnboardingView`)
// supplies the progress and the flow's Back through `\.onboardingChrome`. In the flow, Back and the progress
// sit in one header that stays put while the pages slide under it (`OnboardingView`); the page only reports
// what its header needs.

/// What the coordinator hands every page: the progress and the flow's Back (nil where Back is not offered).
struct OnboardingChrome: Sendable {
    var progress = OnboardingProgress(index: 1, count: OnboardingFlowState.pageCount)
    var back: (@MainActor @Sendable () -> Void)?
    /// Set by `OnboardingView`, which draws the header itself: the page then reports its Back and busy state here
    /// instead of drawing them. Nil (a preview), the page draws its own header.
    var reportHeader: (@MainActor @Sendable (OnboardingHeaderRequest) -> Void)?
}

/// What the page on screen asks of the flow's fixed header: its Back (the flow's, a sub-step's own, or none) and
/// whether one of its actions is running (Back is disabled meanwhile).
struct OnboardingHeaderRequest {
    var back: OnboardingBack = .flow
    var busy = false
}

extension EnvironmentValues {
    /// Set by `OnboardingView` around each page. The default (a preview) shows step 1 without Back.
    @Entry var onboardingChrome = OnboardingChrome()
    /// Set by `OnboardingPage` around its hero: the symbol tile draws smaller on a short screen.
    @Entry var onboardingHeroSize = SetupHeroSize.full
}

/// One pinned action: a title and its work. While `perform` runs both actions are disabled, so a double tap
/// cannot run it twice.
struct OnboardingAction {
    let title: String
    let identifier: String?
    let perform: @MainActor () async -> Void
    /// False shows the action in its disabled style, for example Continue with nothing entered (N5).
    var isEnabled = true

    init(
        _ title: String, identifier: String? = nil, isEnabled: Bool = true, perform: @escaping @MainActor () async -> Void
    ) {
        self.title = title
        self.identifier = identifier
        self.isEnabled = isEnabled
        self.perform = perform
    }
}

/// What the page's Back chevron does: the flow's Back (the default), a page's own sub-step Back, or none.
enum OnboardingBack {
    case flow
    case action(@MainActor () -> Void)
    case hidden
}

/// The delayed focus on a page's heading. A title change or leaving the page cancels the task, and a cancelled
/// wait must not move VoiceOver.
@MainActor
enum OnboardingHeadingFocus {
    static func request(after wait: @MainActor () async throws -> Void, focus: @MainActor () -> Void) async {
        do { try await wait() } catch { return }
        guard !Task.isCancelled else { return }
        focus()
    }
}

/// The page container. `hero` is usually `OnboardingHeroTile(symbol:)` (the `symbol:` initialiser); Welcome
/// passes its brand art.
struct OnboardingPage<Hero: View, Content: View>: View {
    let title: String
    let message: String?
    let primary: OnboardingAction?
    let secondary: OnboardingAction?
    let back: OnboardingBack
    let hero: Hero
    let content: Content

    @Environment(\.onboardingChrome) private var chrome
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var headingFocused: Bool
    @State private var busy = false
    /// The scroll area's height, measured: a short screen shrinks, then drops, the hero before anything else.
    @State private var availableHeight: CGFloat = 0
    /// Welcome keeps its logo whatever the height: it is the one spacious page.
    private var keepsHero = false

    /// This page keeps its hero at every height (Welcome's logo).
    func keepingHero() -> Self {
        var page = self
        page.keepsHero = true
        return page
    }

    init(title: String, message: String? = nil, primary: OnboardingAction?, secondary: OnboardingAction? = nil,
         back: OnboardingBack = .flow, @ViewBuilder hero: () -> Hero, @ViewBuilder content: () -> Content) {
        self.title = title
        self.message = message
        self.primary = primary
        self.secondary = secondary
        self.back = back
        self.hero = hero()
        self.content = content()
    }

    private static var messageID: String { "onboarding.message" }

    var body: some View {
        ScrollViewReader { proxy in
            scroller
                // A new reason (a refusal, a return from Settings) is brought into view above the pinned actions.
                .onChange(of: message) {
                    guard message != nil else { return }
                    withAnimation(OnboardingPageMotion.animation(reduceMotion: reduceMotion)) {
                        proxy.scrollTo(Self.messageID, anchor: .top)
                    }
                }
        }
    }

    private var scroller: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: heroSize == .full ? MagraSpace.l : MagraSpace.m) {
                // Hero, title and message are centred on every page; grouped content keeps its leading edge.
                if heroSize != .hidden {
                    hero
                        .environment(\.onboardingHeroSize, heroSize)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, heroSize == .full ? MagraSpace.xs : 0)
                }
                Text(title)
                    .font(MagraType.sheetTitle)
                    .foregroundStyle(MagraColor.text)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($headingFocused)
                    .accessibilityIdentifier("onboarding.title")
                if let message {
                    Text(message)
                        .font(MagraType.insight)
                        .foregroundStyle(MagraColor.text2)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                        .id(Self.messageID)
                }
                content
            }
            .padding(.horizontal, MagraSpace.xl)
            .padding(.vertical, heroSize == .full ? MagraSpace.xl : MagraSpace.m)
            .magraReadableColumn()
        }
        .scrollBounceBehavior(.basedOnSize)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { availableHeight = $0 }
        .safeAreaBar(edge: .bottom, spacing: 0) { actions }
        .toolbar {
            // In the flow the pager owns the bar; on its own (a preview) the page fills it.
            if chrome.reportHeader == nil {
                OnboardingToolbar(progress: chrome.progress, back: backAction, busy: busy)
            }
        }
        // The new heading takes VoiceOver focus once the page (or a sub-step's title) has settled.
        .task(id: title) {
            await OnboardingHeadingFocus.request(
                after: { try await Task.sleep(for: MagraDuration.confirmation) }, focus: { headingFocused = true })
        }
        // The flow's header follows this page: on appearing, on a sub-step (a new title) and while busy.
        .onChange(of: headerKey, initial: true) {
            chrome.reportHeader?(OnboardingHeaderRequest(back: back, busy: busy))
        }
    }

    private var heroSize: SetupHeroSize {
        SetupHeroSize.size(availableHeight: Double(availableHeight), keepsHero: keepsHero)
    }

    /// What decides the header: the sub-step (its title), the kind of Back and whether an action runs.
    private var headerKey: [String] {
        let kind = switch back {
        case .flow: "flow"
        case .action: "action"
        case .hidden: "hidden"
        }
        return [title, kind, busy ? "busy" : "idle"]
    }

    private var backAction: (@MainActor () -> Void)? {
        switch back {
        case .flow: chrome.back
        case let .action(action): action
        case .hidden: nil
        }
    }

    @ViewBuilder private var actions: some View {
        if primary != nil || secondary != nil {
            VStack(spacing: MagraSpace.xs) {
                if let primary {
                    Button { run(primary) } label: {
                        Text(primary.title)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .trackexPrimaryAction()
                    .disabled(!primary.isEnabled)
                    .accessibilityIdentifier(primary.identifier ?? "onboarding.primary")
                }
                if let secondary {
                    OnboardingTextButton(secondary.title, identifier: secondary.identifier ?? "onboarding.secondary") {
                        run(secondary)
                    }
                }
            }
            .disabled(busy)
            .padding(.horizontal, MagraSpace.xl)
            .padding(.top, MagraSpace.s)
            .padding(.bottom, MagraSpace.s)
            .magraReadableColumn()
        }
    }

    private func run(_ action: OnboardingAction) {
        guard !busy else { return }
        busy = true
        Task {
            await action.perform()
            busy = false
        }
    }
}

extension OnboardingPage where Hero == OnboardingHeroTile {
    /// The usual page: an SF Symbol in the accent hero tile.
    init(symbol: String, title: String, message: String? = nil, primary: OnboardingAction?,
         secondary: OnboardingAction? = nil, back: OnboardingBack = .flow, @ViewBuilder content: () -> Content) {
        self.init(title: title, message: message, primary: primary, secondary: secondary, back: back,
                  hero: { OnboardingHeroTile(symbol: symbol) }, content: content)
    }
}

extension OnboardingPage where Hero == OnboardingHeroTile, Content == EmptyView {
    /// A page with no grouped content (the notification hand-off, an expired invitation).
    init(symbol: String, title: String, message: String? = nil, primary: OnboardingAction?,
         secondary: OnboardingAction? = nil, back: OnboardingBack = .flow) {
        self.init(title: title, message: message, primary: primary, secondary: secondary, back: back,
                  hero: { OnboardingHeroTile(symbol: symbol) }, content: { EmptyView() })
    }
}

/// The setup progress: the system's linear progress view, `index` of `count` steps. One accessibility element:
/// "Step N of 8".
struct OnboardingProgressBar: View {
    let progress: OnboardingProgress

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ProgressView(value: Double(progress.index), total: Double(max(1, progress.count)))
            .frame(width: OnboardingProgressBar.width)
            .animation(TrackexMotion.acknowledge(reduceMotion: reduceMotion || UITestArguments.reducesMotion), value: progress)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(progress.accessibilityLabel)
            .accessibilityIdentifier("onboarding.progress")
    }

    /// The bar's width as the navigation bar's title.
    static let width: CGFloat = 180
}

/// The page's hero: a large SF Symbol in the accent, hierarchical, as the system's own setup screens draw it.
/// Decorative, so hidden from VoiceOver.
struct OnboardingHeroTile: View {
    let symbol: String
    @Environment(\.onboardingHeroSize) private var size

    var body: some View {
        Image(systemName: symbol)
            .font(size == .reduced ? .largeTitle : TrackexType.heroSymbol)
            .imageScale(.large)
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(.tint)
            .accessibilityHidden(true)
    }
}

/// Grouped facts: the system's group box with dividers between its rows (`OnboardingFactRow`, or any row view).
struct OnboardingFactGroup<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        GroupBox {
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 { Divider() }
                        row
                    }
                }
            }
        }
    }
}

/// The colour of a fact row's symbol: the accent for plain facts, a status colour where a state is reported
/// (the connection test and loading stages).
enum OnboardingFactTone: Sendable {
    case accent, good, bad, pending

    var color: Color {
        switch self {
        case .accent: .accentColor
        case .good: MagraColor.success
        case .bad: MagraColor.danger
        case .pending: MagraColor.text3
        }
    }
}

/// One row of an `OnboardingFactGroup`: an optional symbol, a title, an optional detail line and an optional
/// trailing accessory (a Copy button). The symbol is decorative; title and detail read as one element.
struct OnboardingFactRow<Accessory: View>: View {
    let symbol: String?
    let title: String
    let detail: String?
    let tone: OnboardingFactTone
    let accessory: Accessory

    init(symbol: String?, title: String, detail: String? = nil, tone: OnboardingFactTone = .accent,
         @ViewBuilder accessory: () -> Accessory) {
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.tone = tone
        self.accessory = accessory()
    }

    var body: some View {
        // The symbol sits on the title's line, not halfway down a row whose detail wraps.
        HStack(alignment: .firstTextBaseline, spacing: MagraSpace.m) {
            if let symbol {
                Image(systemName: symbol)
                    .font(MagraType.label)
                    .foregroundStyle(tone.color)
                    .frame(minWidth: MagraSpace.xl)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: MagraSpace.xs) {
                Text(title)
                    .font(MagraType.cardTitle)
                    .foregroundStyle(MagraColor.text)
                if let detail {
                    Text(detail)
                        .font(MagraType.footnote)
                        .foregroundStyle(MagraColor.text2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            accessory
        }
        .padding(.vertical, MagraSpace.s)
    }
}

extension OnboardingFactRow where Accessory == EmptyView {
    init(symbol: String?, title: String, detail: String? = nil, tone: OnboardingFactTone = .accent) {
        self.init(symbol: symbol, title: title, detail: detail, tone: tone) { EmptyView() }
    }
}

/// A plain accent text action, the system's borderless button at the large size: the pinned secondary action,
/// and inline actions such as "Paste Invitation".
struct OnboardingTextButton: View {
    let title: String
    let identifier: String?
    let action: () -> Void

    init(_ title: String, identifier: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.identifier = identifier
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.borderless)
        .controlSize(.large)
        .frame(minHeight: MagraLayout.minimumTapTarget)
        .contentShape(Rectangle())
        .accessibilityIdentifier(identifier ?? title)
    }
}
/// The large glyph on the Settings pairing sheet (`PairingView`): the same hero as first run.
typealias OnboardingGlyph = OnboardingHeroTile
