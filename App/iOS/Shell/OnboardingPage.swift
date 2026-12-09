import SwiftUI
import TrackexUI

// The shared first-run page (docs/design/DESIGN.md, "First run"; docs/design/mockups/onboarding.html): Back and
// the segmented progress in the safe top inset; the hero tile, title, body and grouped content scrolling
// together; the primary accent capsule and a secondary text action pinned above the home indicator. Every page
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: MagraSpace.l) {
                hero
                    .padding(.bottom, MagraSpace.xs)
                Text(title)
                    .font(MagraType.sheetTitle)
                    .foregroundStyle(MagraColor.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($headingFocused)
                    .accessibilityIdentifier("onboarding.title")
                if let message {
                    Text(message)
                        .font(MagraType.insight)
                        .foregroundStyle(MagraColor.text2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                content
            }
            .padding(.horizontal, MagraSpace.xl)
            .padding(.vertical, MagraSpace.xl)
            .magraReadableColumn()
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .top, spacing: 0) {
            if chrome.reportHeader == nil {
                OnboardingHeader(progress: chrome.progress, back: backAction, busy: busy)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { actions }
        .background(MagraColor.ground)
        .toolbar(.hidden, for: .navigationBar)
        // The new heading takes VoiceOver focus once the page (or a sub-step's title) has settled.
        .task(id: title) {
            try? await Task.sleep(for: MagraDuration.confirmation)
            headingFocused = true
        }
        // The flow's header follows this page: on appearing, on a sub-step (a new title) and while busy.
        .onChange(of: headerKey, initial: true) {
            chrome.reportHeader?(OnboardingHeaderRequest(back: back, busy: busy))
        }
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
                            .padding(.horizontal, MagraSpace.l)
                            .padding(.vertical, MagraSpace.s)
                    }
                    .buttonStyle(TrackexPrimaryButtonStyle())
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
            .padding(.top, MagraSpace.m)
            .padding(.bottom, MagraSpace.sheetBottomPadding)
            .magraReadableColumn()
            .background(MagraColor.ground)
            .overlay(alignment: .top) {
                Rectangle().fill(MagraColor.hairline).frame(height: MagraLayout.hairlineWidth).accessibilityHidden(true)
            }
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

/// The eight segments; `index` of them filled. The empty track is magra's meter track (text 2 at 18%): the well
/// colour it used is the page ground in light appearance, which hid it (design review 9 Dec B3).
/// One accessibility element: "Step N of 8".
struct OnboardingProgressBar: View {
    let progress: OnboardingProgress

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let height: CGFloat = 4

    var body: some View {
        HStack(spacing: MagraSpace.xs) {
            ForEach(1...max(1, progress.count), id: \.self) { segment in
                Capsule()
                    .fill(segment <= progress.index ? Color.accentColor : MagraColor.track)
                    .frame(height: Self.height)
            }
        }
        .frame(maxWidth: .infinity)
        .animation(TrackexMotion.acknowledge(reduceMotion: reduceMotion || UITestArguments.reducesMotion), value: progress)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(progress.accessibilityLabel)
        .accessibilityIdentifier("onboarding.progress")
    }
}

/// The page's hero: an SF Symbol in a soft accent tile. Decorative, so hidden from VoiceOver.
struct OnboardingHeroTile: View {
    let symbol: String

    @ScaledMetric(relativeTo: .largeTitle) private var tile: CGFloat = 64

    var body: some View {
        Image(systemName: symbol)
            .font(TrackexType.heroSymbol)
            .foregroundStyle(.tint)
            .frame(width: tile, height: tile)
            .background(
                Color.accentColor.opacity(MagraOpacity.medium),
                in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// Grouped facts: one raised card with hairlines between its rows (`OnboardingFactRow`, or any row view).
struct OnboardingFactGroup<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        MagraCard(padding: 0) {
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 {
                            Rectangle().fill(MagraColor.hairline).frame(height: MagraLayout.hairlineWidth)
                                .accessibilityHidden(true)
                        }
                        row
                    }
                }
            }
        }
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
                    Image(systemName: fact.symbol)
                        .foregroundStyle(MagraColor.text2)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, MagraSpace.s)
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
        HStack(spacing: MagraSpace.m) {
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
        .padding(MagraSpace.m)
        .frame(minHeight: MagraLayout.minimumTapTarget + MagraSpace.m, alignment: .leading)
    }
}

extension OnboardingFactRow where Accessory == EmptyView {
    init(symbol: String?, title: String, detail: String? = nil, tone: OnboardingFactTone = .accent) {
        self.init(symbol: symbol, title: title, detail: detail, tone: tone) { EmptyView() }
    }
}

/// A plain accent text action with a 44 pt target: the pinned secondary action, and inline actions such as
/// "Hub setup guide" or "Paste invitation".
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
                .font(MagraType.label)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: MagraLayout.minimumTapTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(MagraLinkButtonStyle())
        .accessibilityIdentifier(identifier ?? title)
    }
}

/// The large glyph in a soft accent tile on the Settings pairing sheet (`PairingView`).
struct OnboardingGlyph: View {
    let symbol: String

    private static let tile: CGFloat = 96

    var body: some View {
        Image(systemName: symbol)
            .font(TrackexType.heroSymbol)
            .imageScale(.large)
            .foregroundStyle(.tint)
            .frame(width: Self.tile, height: Self.tile)
            .background(
                Color.accentColor.opacity(MagraOpacity.tint),
                in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}
