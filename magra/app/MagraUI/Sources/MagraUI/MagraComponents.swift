// magra-v1 app leg: components.
// Interactive colour is the product accent set with `.magraAccent(...)` (tint for links and icons; buttons
// compute opaque fills and labels from its hex pair). Nothing with text on it fades when pressed or disabled.
// Tesatlas structure (grouped ground, cards at one 10pt continuous radius, hairline borders, no shadows)
// carrying magra content rules (value and unit split, status as a word, names never cut,
// missing data named, never zeroed).

import SwiftUI

// MARK: - Card

/// A card: the app's one container. Card fill, 10pt continuous corners, 0.5pt hairline, no shadow.
public struct MagraCard<Content: View>: View {
    private let padding: CGFloat
    private let content: Content

    public init(padding: CGFloat = MagraSpace.cardPadding, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.content = content()
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous)
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(MagraColor.card, in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(MagraColor.hairline, lineWidth: MagraLayout.hairlineWidth) }
    }
}

// MARK: - Section

/// A section of a tab: a bold header (title, optional count, optional single action), then its cards.
public struct MagraSection<Content: View>: View {
    private let title: String
    private let count: String?
    private let actionTitle: String?
    private let action: (() -> Void)?
    private let content: Content

    public init(_ title: String, count: String? = nil, actionTitle: String? = nil, action: (() -> Void)? = nil,
                @ViewBuilder content: () -> Content) {
        self.title = title
        self.count = count
        self.actionTitle = actionTitle
        self.action = action
        self.content = content()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.s) {
            HStack(alignment: .firstTextBaseline, spacing: MagraSpace.s) {
                Text(title).font(MagraType.section).accessibilityAddTraits(.isHeader)
                if let count { Text(count).font(MagraType.subtitle).foregroundStyle(MagraColor.text2).monospacedDigit() }
                Spacer(minLength: MagraSpace.s)
                if let actionTitle, let action {
                    Button(action: action) {
                        HStack(spacing: MagraSpace.xs) {
                            Text(actionTitle)
                            Image(magra: .arrowRight).imageScale(.small)
                        }
                        .font(MagraType.subtitle)
                    }
                    .buttonStyle(MagraLinkButtonStyle())
                    .frame(minHeight: MagraLayout.minimumTapTarget)
                }
            }
            content
        }
    }
}

// MARK: - Rows (the ledger inside a card)

/// One record: title and sub-line on the left, the main value on the right, a chevron when it opens something.
/// Top-aligned; nothing truncates. At accessibility text sizes the value and status move under the title.
public struct MagraRow: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    private let title: String
    private let subtitle: String?
    private let value: String?
    private let status: MagraStatus?
    private let showsChevron: Bool

    public init(_ title: String, subtitle: String? = nil, value: String? = nil, status: MagraStatus? = nil, showsChevron: Bool = false) {
        self.title = title
        self.subtitle = subtitle
        self.value = value
        self.status = status
        self.showsChevron = showsChevron
    }

    public var body: some View {
        let stacked = typeSize.isAccessibilitySize
        HStack(alignment: .firstTextBaseline, spacing: MagraSpace.m) {
            let layout = stacked
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: MagraSpace.xs))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: MagraSpace.m))
            layout {
                VStack(alignment: .leading, spacing: MagraSpace.stack) {
                    Text(title).font(MagraType.bodyEmphasized).foregroundStyle(MagraColor.text)
                    if let subtitle { Text(subtitle).font(MagraType.caption).foregroundStyle(MagraColor.text2) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if value != nil || status != nil {
                    VStack(alignment: stacked ? .leading : .trailing, spacing: MagraSpace.stack) {
                        if let value {
                            Text(value).font(MagraType.bodyEmphasized).monospacedDigit()
                                .multilineTextAlignment(stacked ? .leading : .trailing)
                        }
                        if let status { status }
                    }
                    .layoutPriority(1)
                }
            }
            if showsChevron {
                Image(magra: .chevronRight)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(MagraColor.text3)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, MagraSpace.m)
        .frame(minHeight: MagraLayout.rowMinHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Rows inside one card, separated by full-width hairlines (no inset, no grouping inside).
public struct MagraRows<Data: RandomAccessCollection, Row: View>: View where Data.Element: Identifiable {
    private let data: Data
    private let row: (Data.Element) -> Row

    public init(_ data: Data, @ViewBuilder row: @escaping (Data.Element) -> Row) {
        self.data = data
        self.row = row
    }

    public var body: some View {
        MagraCard(padding: 0) {
            VStack(spacing: 0) {
                ForEach(Array(data.enumerated()), id: \.element.id) { index, element in
                    if index > 0 { Rectangle().fill(MagraColor.hairline).frame(height: MagraLayout.hairlineWidth) }
                    row(element).padding(.horizontal, MagraSpace.cardPadding)
                }
            }
        }
    }
}

// MARK: - Status and trust

/// A status is a word in its tone. Never colour alone, never a pill or badge.
public struct MagraStatus: View {
    public enum Tone: Sendable { case success, info, warning, danger, neutral }
    private let word: String
    private let tone: Tone

    public init(_ word: String, tone: Tone) {
        self.word = word
        self.tone = tone
    }

    public var body: some View {
        Text(word).font(.system(.subheadline, weight: .semibold)).foregroundStyle(color)
    }

    private var color: Color {
        switch tone {
        case .success: MagraColor.success
        case .info: MagraColor.info
        case .warning: MagraColor.warning
        case .danger: MagraColor.danger
        case .neutral: MagraColor.text2
        }
    }
}

/// How far a value can be trusted, named exactly (from Tesatlas). Missing data is named, never zeroed.
public enum MagraTrust: String, CaseIterable, Sendable {
    case exact = "Exact", derived = "Derived", estimated = "Estimated", lowConfidence = "Low confidence", unavailable = "Unavailable"

    var systemName: String {
        switch self {
        case .exact: "checkmark.seal"
        case .derived: "function"
        case .estimated: "plusminus"
        case .lowConfidence: "exclamationmark.circle"
        case .unavailable: "minus.circle"
        }
    }
}

public struct MagraTrustLabel: View {
    private let trust: MagraTrust
    public init(_ trust: MagraTrust) { self.trust = trust }
    public var body: some View {
        Label(trust.rawValue, systemImage: trust.systemName)
            .font(MagraType.footnote)
            .foregroundStyle(trust == .lowConfidence ? MagraColor.warning : MagraColor.text2)
    }
}

// MARK: - Meter

/// A 6pt share bar on a track. Always beside its number or with an accessibility label.
public struct MagraMeter: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let share: Double
    private let tint: Color
    private let label: String

    public init(share: Double, tint: Color = MagraColor.seriesProgress, label: String) {
        self.share = min(max(share, 0), 1)
        self.tint = tint
        self.label = label
    }

    public var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(MagraColor.track)
                Capsule().fill(tint).frame(width: proxy.size.width * share)
            }
        }
        .frame(height: MagraLayout.meterHeight)
        .animation(MagraMotion.value(reduceMotion: reduceMotion), value: share)
        .accessibilityElement()
        .accessibilityLabel(label)
    }
}

// MARK: - Metric tile (the app's figure)

/// A figure: icon and label, the value with its unit split off and smaller, then one note, one named
/// comparison or one meter. With a topic, the label and icon take the topic ink (B5); the value stays primary.
public struct MagraMetricTile: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let label: String
    private let icon: MagraIcon
    private let value: String
    private let numericValue: Double?
    private let unit: String?
    private let note: String?
    private let comparison: MagraComparison?
    private let meter: (share: Double, tint: Color)?
    private let topic: MagraTopic?

    public init(_ label: String, icon: MagraIcon, value: String, numericValue: Double? = nil, unit: String? = nil,
                note: String? = nil, comparison: MagraComparison? = nil, meter: (share: Double, tint: Color)? = nil,
                topic: MagraTopic? = nil) {
        self.label = label
        self.icon = icon
        self.value = value
        self.numericValue = numericValue
        self.unit = unit
        self.note = note
        self.comparison = comparison
        self.meter = meter
        self.topic = topic
    }

    public var body: some View {
        MagraCard {
            VStack(alignment: .leading, spacing: MagraSpace.xs) {
                Label(label, magra: icon)
                    .font(topic == nil ? MagraType.label : MagraType.bodyEmphasized.leading(.tight))
                    .foregroundStyle(topic?.ink ?? MagraColor.text2)
                MagraValueText(value: value, numericValue: numericValue, unit: unit, font: MagraType.metricValue)
                if let meter {
                    MagraMeter(share: meter.share, tint: meter.tint, label: "\(label) \(value)").padding(.top, MagraSpace.xs)
                } else if let comparison {
                    comparison
                } else if let note {
                    Text(note).font(MagraType.caption).foregroundStyle(MagraColor.text2)
                }
            }
            .frame(maxWidth: .infinity, minHeight: MagraLayout.tileMinHeight - MagraSpace.cardPadding * 2,
                   maxHeight: .infinity, alignment: .topLeading)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A value with its unit split off: rounded, monospaced digits, numeric content transition; the unit in
/// `.subheadline` text-2 and conventional case (kcal, bpm, kWh). Wraps rather than truncates.
public struct MagraValueText: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let value: String
    private let numericValue: Double?
    private let unit: String?
    private let font: Font

    public init(value: String, numericValue: Double? = nil, unit: String? = nil, font: Font = MagraType.metricValue) {
        self.value = value
        self.numericValue = numericValue
        self.unit = unit
        self.font = font
    }

    public var body: some View {
        let figure = Text(value).font(font).monospacedDigit().foregroundStyle(MagraColor.text)
        let unitText = Text(unit.map { "\u{2009}\($0)" } ?? "").font(MagraType.subtitle).foregroundStyle(MagraColor.text2)
        Text("\(figure)\(unitText)")
            .contentTransition(reduceMotion ? .opacity : .numericText(value: numericValue ?? 0))
            .animation(MagraMotion.value(reduceMotion: reduceMotion), value: value)
    }
}

/// Figures in a grid: two columns on compact width, three on regular, one at accessibility text sizes, 12pt apart.
public struct MagraMetricGrid<Content: View>: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    private let content: Content
    public init(@ViewBuilder content: () -> Content) { self.content = content() }
    public var body: some View {
        let count = typeSize.isAccessibilitySize ? 1 : (sizeClass == .regular ? 3 : 2)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: MagraSpace.tileGrid), count: count),
                  spacing: MagraSpace.tileGrid) { content }
    }
}

// MARK: - Buttons
// Every label/fill pair is opaque and computed from the accent's hex pair (`MagraAccent.primary(pressed:)`,
// `.secondary(pressed:)`, `.link(pressed:)`), so each state's contrast is a measured number, never a blend
// with whatever is beneath. `MagraAccent.contrastProblems` checks every state; docs/08-app-leg.md lists them.

/// The one filled button on a screen: full width, 48pt, accent fill, on-accent label. Pressed, the fill
/// moves 16% away from its ink; disabled, text-2 on the disabled fill.
public struct MagraPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.magraAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        let colours = accent.primary(pressed: configuration.isPressed)
        configuration.label
            .font(MagraType.cardTitle)
            .frame(maxWidth: .infinity, minHeight: MagraLayout.buttonHeight)
            .foregroundStyle(isEnabled ? colours.label.color : MagraColor.text2)
            .background(isEnabled ? colours.fill.color : MagraColor.disabledFill)
            .clipShape(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
            .animation(MagraMotion.acknowledge(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

/// A secondary action: accent label on an opaque accent wash (10% over the card, 18% pressed), the label
/// deepened only as far as 4.5:1 needs. Pass a status tint only when the action answers that status
/// (Try Again after a failure takes `.danger`). Disabled: text-2 on the disabled fill.
public struct MagraSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.magraAccent) private var accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let tint: MagraAccent?
    public init(tint: MagraAccent? = nil) { self.tint = tint }
    public func makeBody(configuration: Configuration) -> some View {
        let colours = (tint ?? accent).secondary(pressed: configuration.isPressed)
        configuration.label
            .font(MagraType.bodyEmphasized)
            .padding(.horizontal, MagraSpace.l)
            .frame(minHeight: MagraLayout.minimumTapTarget)
            .foregroundStyle(isEnabled ? colours.label.color : MagraColor.text2)
            .background(isEnabled ? colours.fill.color : MagraColor.disabledFill,
                        in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
            .animation(MagraMotion.acknowledge(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

/// A text action on the ground (a section's "All"): the accent; pressed, it deepens 16% (raising contrast)
/// instead of fading. Disabled: text-2.
public struct MagraLinkButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.magraAccent) private var accent
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isEnabled ? accent.link(pressed: configuration.isPressed).label.color : MagraColor.text2)
            .contentShape(Rectangle())
    }
}

/// A row, card or control that opens something: the label never fades (a faded label drops under 4.5:1).
/// Pressed, it lays the opaque well colour behind the label, `bleed` past its sides (a row inside a card
/// passes the card padding); `pressedFill: false` leaves the press to the surface (a glass control).
public struct MagraPlainButtonStyle: ButtonStyle {
    private let bleed: CGFloat
    private let pressedFill: Bool
    public init(bleed: CGFloat = 0, pressedFill: Bool = true) {
        self.bleed = bleed
        self.pressedFill = pressedFill
    }
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, bleed)
            .background(pressedFill && configuration.isPressed ? MagraColor.well : Color.clear)
            .padding(.horizontal, -bleed)
            .contentShape(Rectangle())
    }
}

public extension View {
    /// Liquid Glass for the one floating secondary control (onboarding), where the system offers it.
    @ViewBuilder func magraGlassControl() -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
        } else {
            self.background(.regularMaterial, in: RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
        }
    }
}

// MARK: - States

/// Loading without layout shift: a skeleton of the same height crossfades into the content. No spinner, no shimmer.
public struct MagraLoadingSwap<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let isLoading: Bool
    private let height: CGFloat
    private let content: Content

    public init(isLoading: Bool, height: CGFloat, @ViewBuilder content: () -> Content) {
        self.isLoading = isLoading
        self.height = height
        self.content = content()
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            if isLoading {
                MagraCard {
                    VStack(alignment: .leading, spacing: MagraSpace.s) {
                        bar(width: 0.4)
                        bar(width: 0.7)
                        bar(width: 0.55)
                    }
                }
                .frame(height: height)
                .transition(.opacity)
                .accessibilityLabel("Loading")
            } else {
                content.frame(minHeight: height, alignment: .topLeading).transition(.opacity)
            }
        }
        .animation(MagraMotion.swap(reduceMotion: reduceMotion), value: isLoading)
    }

    private func bar(width: CGFloat) -> some View {
        GeometryReader { proxy in
            RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous)
                .fill(MagraColor.well)
                .frame(width: proxy.size.width * width)
        }
        .frame(height: MagraLayout.skeletonBarHeight)
    }
}

/// Genuinely empty data: one sentence saying why, one action if there is one.
public struct MagraEmptyState: View {
    private let title: String
    private let message: String
    private let icon: MagraIcon
    private let actionTitle: String?
    private let action: (() -> Void)?

    public init(_ title: String, message: String, icon: MagraIcon, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.title = title
        self.message = message
        self.icon = icon
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        MagraCard {
            VStack(alignment: .leading, spacing: MagraSpace.s) {
                Label(title, magra: icon).font(MagraType.cardTitle)
                Text(message).font(MagraType.body).foregroundStyle(MagraColor.text2)
                if let actionTitle, let action {
                    Button(actionTitle, action: action).buttonStyle(MagraSecondaryButtonStyle()).padding(.top, MagraSpace.xs)
                }
            }
        }
    }
}

/// A failed read: title, one sentence of cause and next step, Try Again in the danger tint.
public struct MagraErrorState: View {
    private let title: String
    private let message: String
    private let retry: () -> Void

    public init(_ title: String = "Data unavailable", message: String, retry: @escaping () -> Void) {
        self.title = title
        self.message = message
        self.retry = retry
    }

    public var body: some View {
        MagraCard {
            VStack(alignment: .leading, spacing: MagraSpace.s) {
                Label(title, magra: .triangleAlert).font(MagraType.cardTitle).foregroundStyle(MagraColor.danger)
                Text(message).font(MagraType.body).foregroundStyle(MagraColor.text2)
                Button("Try Again", action: retry)
                    .buttonStyle(MagraSecondaryButtonStyle(tint: .danger))
                    .padding(.top, MagraSpace.xs)
            }
        }
    }
}

// MARK: - Screen scaffolding

public extension View {
    /// A tab's page: grouped ground, 16pt edges, sections 16pt apart, clear of the tab bar.
    /// Pass `ground: false` when the page sits on `magraInsightGround(_:)` instead.
    func magraTabPage(ground: Bool = true) -> some View {
        self.padding(.horizontal, MagraSpace.screenPadding)
            .padding(.bottom, MagraSpace.xl)
            .frame(maxWidth: .infinity, alignment: .top)
            .background(ground ? MagraColor.ground : Color.clear)
    }

    /// The tab bar shrinks while the content scrolls down (iOS 26 Liquid Glass tab bar); no-op before.
    @ViewBuilder func magraTabBarBehaviour() -> some View {
        #if os(iOS)
        if #available(iOS 26.0, *) { self.tabBarMinimizeBehavior(.onScrollDown) } else { self }
        #else
        self
        #endif
    }

    /// Readable column for onboarding, sheets and overlays on wide screens.
    func magraReadableColumn() -> some View {
        self.frame(maxWidth: MagraLayout.contentMaxWidth).frame(maxWidth: .infinity)
    }
}
