// magra-v1 app leg: the insight pattern (opt-in).
// A single-topic insight page: one original visual, one finding, one sentence of period or basis, then the
// evidence (chips, a trend chart, metric rows). Topic hue is decorative (label, icon, hero visual, chart marks);
// the product accent stays on actions and status colours stay on status words. Dense ledger screens and
// multi-topic overviews keep the neutral ground. Voice: a finding and a comparison, never praise.

import SwiftUI

// MARK: - Comparison

/// A named comparison under a value ("30-day average 81%"). Never an unnamed "Avg"; build averages with
/// `average(_:of:minimumCount:format:)`, which returns nil when there is too little data to state one.
public struct MagraComparison: View, Sendable {
    public let name: String
    public let value: String

    /// Value-only, so it can be built off the main actor (sample data, view models).
    nonisolated public init(_ name: String, value: String) {
        self.name = name
        self.value = value
    }

    /// The mean of `values` named `name`, or nil when there are fewer than `minimumCount` values.
    nonisolated public static func average(_ name: String, of values: [Double], minimumCount: Int = 7,
                               format: (Double) -> String) -> MagraComparison? {
        guard values.count >= max(minimumCount, 1) else { return nil }
        return MagraComparison(name, value: format(values.reduce(0, +) / Double(values.count)))
    }

    public var body: some View {
        let nameText = Text(name).foregroundStyle(MagraColor.text2)
        let valueText = Text(value).fontWeight(.semibold).monospacedDigit().foregroundStyle(MagraColor.text2)
        Text("\(nameText) \(valueText)").font(MagraType.footnote)
    }
}

// MARK: - Topic label

/// A topic's name with its icon in the topic ink (4.5:1 on the card in both appearances).
public struct MagraTopicLabel: View {
    private let title: String
    private let icon: MagraIcon
    private let topic: MagraTopic

    public init(_ title: String, icon: MagraIcon, topic: MagraTopic) {
        self.title = title
        self.icon = icon
        self.topic = topic
    }

    public var body: some View {
        Label(title, magra: icon)
            .font(MagraType.label.weight(.semibold))
            .foregroundStyle(topic.ink)
    }
}

// MARK: - Metric row

/// A topic metric inside a card (B5): topic label, the value in primary ink, then a named comparison.
/// A nil value reads "Unavailable", never zero. The chevron shows only when the row opens something.
public struct MagraMetricRow: View {
    private let title: String
    private let icon: MagraIcon
    private let topic: MagraTopic
    private let value: String?
    private let numericValue: Double?
    private let unit: String?
    private let comparison: MagraComparison?
    private let opens: Bool

    public init(_ title: String, icon: MagraIcon, topic: MagraTopic, value: String?, numericValue: Double? = nil,
                unit: String? = nil, comparison: MagraComparison? = nil, opens: Bool = false) {
        self.title = title
        self.icon = icon
        self.topic = topic
        self.value = value
        self.numericValue = numericValue
        self.unit = unit
        self.comparison = comparison
        self.opens = opens
    }

    public var body: some View {
        HStack(alignment: .center, spacing: MagraSpace.m) {
            VStack(alignment: .leading, spacing: MagraSpace.xs) {
                MagraTopicLabel(title, icon: icon, topic: topic)
                if let value {
                    MagraValueText(value: value, numericValue: numericValue, unit: unit, font: MagraType.metricSecondaryValue)
                } else {
                    Label(MagraTrust.unavailable.rawValue, systemImage: MagraTrust.unavailable.systemName)
                        .font(MagraType.bodyEmphasized)
                        .foregroundStyle(MagraColor.text2)
                }
                if let comparison { comparison }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if opens {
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

// MARK: - Hero

/// The top of a single-topic insight page (B4): one original visual, the finding as a sentence in `.title`
/// bold, one regular-weight sentence giving the period or basis, and an optional trust label.
/// The visual is the product's own drawing; never Apple's rings, hearts, petals or illustrations.
public struct MagraInsightHero<Visual: View>: View {
    private let finding: String
    private let basis: String
    private let label: (title: String, icon: MagraIcon, topic: MagraTopic)?
    private let trust: MagraTrust?
    private let visual: Visual

    public init(_ finding: String, basis: String, label: (title: String, icon: MagraIcon, topic: MagraTopic)? = nil,
                trust: MagraTrust? = nil, @ViewBuilder visual: () -> Visual) {
        self.finding = finding
        self.basis = basis
        self.label = label
        self.trust = trust
        self.visual = visual()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.s) {
            visual
                .frame(maxWidth: .infinity, minHeight: MagraLayout.heroVisualHeight, alignment: .bottomLeading)
                .padding(.bottom, MagraSpace.m)
            if let label { MagraTopicLabel(label.title, icon: label.icon, topic: label.topic) }
            Text(finding)
                .font(MagraType.finding)
                .foregroundStyle(MagraColor.text)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(basis)
                .font(MagraType.insight)
                .foregroundStyle(MagraColor.text2)
                .fixedSize(horizontal: false, vertical: true)
            if let trust { MagraTrustLabel(trust).padding(.top, MagraSpace.xs) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, MagraSpace.heroSpacing)
    }
}

/// An original hero visual: the figure large and rounded, beside a strip of capsules for the recent
/// periods (the latest in the topic mark, earlier ones lighter). Decorative; the chart carries the data.
public struct MagraHeroFigure: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .largeTitle) private var figureSize = MagraLayout.heroFigureSize
    private let value: String
    private let unit: String?
    private let history: [Double]
    private let topic: MagraTopic

    /// `history` is the recent periods, oldest first; the last one is the figure's period.
    public init(value: String, unit: String? = nil, history: [Double], topic: MagraTopic) {
        self.value = value
        self.unit = unit
        self.history = history
        self.topic = topic
    }

    public var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: MagraSpace.m))
            : AnyLayout(HStackLayout(alignment: .bottom, spacing: MagraSpace.l))
        layout {
            HStack(alignment: .firstTextBaseline, spacing: MagraSpace.xs) {
                Text(value)
                    .font(.system(size: figureSize, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(topic.ink)
                if let unit { Text(unit).font(MagraType.section).foregroundStyle(topic.ink) }
            }
            .accessibilityElement(children: .combine)
            columns
                .frame(maxWidth: .infinity)
                .frame(height: MagraLayout.heroVisualHeight * (typeSize.isAccessibilitySize ? 0.5 : 0.6))
                .accessibilityHidden(true)
        }
    }

    private var columns: some View {
        let low = history.min() ?? 0
        let high = history.max() ?? 1
        let span = max(high - low, .ulpOfOne)
        return GeometryReader { proxy in
            HStack(alignment: .bottom, spacing: MagraSpace.xs) {
                ForEach(Array(history.enumerated()), id: \.offset) { index, value in
                    Capsule()
                        .fill(index == history.count - 1 ? AnyShapeStyle(topic.mark)
                                                         : AnyShapeStyle(topic.mark.opacity(MagraOpacity.heroHistory)))
                        .frame(maxWidth: MagraLayout.heroColumnWidth)
                        .frame(height: proxy.size.height * (0.3 + 0.7 * (value - low) / span))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
    }
}

// MARK: - Ground

/// The tinted ground of a single-topic insight page (B2): the topic mark at 7% at the top of the screen,
/// fading out over the upper half, on the system grouped ground. Cards keep the system card fill.
public struct MagraInsightGround: View {
    private let topic: MagraTopic?
    public init(_ topic: MagraTopic?) { self.topic = topic }
    public var body: some View {
        ZStack {
            MagraColor.ground
            if let topic {
                LinearGradient(stops: [
                    .init(color: topic.mark.opacity(MagraOpacity.topicWash), location: 0),
                    .init(color: topic.mark.opacity(0), location: MagraOpacity.topicWashFade),
                ], startPoint: .top, endPoint: .bottom)
            }
        }
        .ignoresSafeArea()
    }
}

public extension View {
    /// Opt-in topic wash for a single-topic insight page; pass nil (or use `magraTabPage()`) elsewhere.
    func magraInsightGround(_ topic: MagraTopic?) -> some View {
        self.background { MagraInsightGround(topic) }
    }
}

// MARK: - Summary chips

/// One chip in a summary strip: a related insight's name, its current reading, its icon and topic.
public struct MagraChip: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let value: String
    public let icon: MagraIcon
    public let topic: MagraTopic

    public init(id: String, title: String, value: String, icon: MagraIcon, topic: MagraTopic) {
        self.id = id
        self.title = title
        self.value = value
        self.icon = icon
        self.topic = topic
    }
}

/// A strip that switches between related insights (B7). Solid topic controls (glass stays for navigation):
/// unselected on the card fill with a hairline, selected filled in the topic ink with on-ink text.
/// Scrolls horizontally; stacks vertically at accessibility text sizes. VoiceOver: "Sleep, High, selected".
public struct MagraSummaryChips: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding private var selection: String
    private let chips: [MagraChip]

    public init(_ chips: [MagraChip], selection: Binding<String>) {
        self.chips = chips
        self._selection = selection
    }

    public var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: MagraSpace.s) { chipViews }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: MagraSpace.s) { chipViews }
                }
                .scrollClipDisabled()
            }
        }
        .sensoryFeedback(.selection, trigger: selection)
        .animation(MagraMotion.acknowledge(reduceMotion: reduceMotion), value: selection)
    }

    private var chipViews: some View {
        ForEach(chips) { chip in
            let isSelected = chip.id == selection
            Button { selection = chip.id } label: { MagraChipLabel(chip: chip, isSelected: isSelected) }
                .buttonStyle(MagraChipButtonStyle(topic: chip.topic, isSelected: isSelected))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(isSelected ? "\(chip.title), \(chip.value), selected" : "\(chip.title), \(chip.value)")
                .accessibilityAddTraits(.isButton)  // "selected" is in the label, so the trait would read it twice
        }
    }
}

struct MagraChipLabel: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let chip: MagraChip
    let isSelected: Bool

    var body: some View {
        HStack(spacing: MagraSpace.s) {
            Image(magra: chip.icon)
                .font(MagraType.bodyEmphasized)
                .foregroundStyle(isSelected ? chip.topic.onInk : chip.topic.mark)
            VStack(alignment: .leading, spacing: 0) {
                Text(chip.title).font(MagraType.footnote)
                    .foregroundStyle(isSelected ? chip.topic.onInk : MagraColor.text2)
                Text(chip.value).font(MagraType.subtitle.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(isSelected ? chip.topic.onInk : MagraColor.text)
            }
        }
        .padding(.horizontal, MagraSpace.m)
        .padding(.vertical, MagraSpace.s)
        .frame(minWidth: typeSize.isAccessibilitySize ? nil : MagraLayout.chipMinWidth,
               maxWidth: typeSize.isAccessibilitySize ? .infinity : nil,
               minHeight: MagraLayout.minimumTapTarget, alignment: .leading)
    }
}

/// A chip's surface. Nothing fades: pressed, an unselected chip takes the opaque well fill and a selected
/// chip's ink fill moves 16% away from its on-topic ink (`MagraTopic.chipFill(pressed:)`).
struct MagraChipButtonStyle: ButtonStyle {
    let topic: MagraTopic
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous)
        let fill = isSelected ? topic.chipFill(pressed: configuration.isPressed).color
                              : (configuration.isPressed ? MagraColor.well : MagraColor.card)
        configuration.label
            .background(fill, in: shape)
            .overlay {
                shape.strokeBorder(isSelected ? fill : MagraColor.hairline,
                                   lineWidth: isSelected ? MagraLayout.chipSelectedBorder : MagraLayout.hairlineWidth)
            }
            .contentShape(shape)
    }
}
