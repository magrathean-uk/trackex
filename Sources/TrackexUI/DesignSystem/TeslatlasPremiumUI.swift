// Source: teslatlas-service (app/Teslatlas/UI/DesignSystem/TeslatlasPremiumUI.swift), AGPL-3.0-only, pruned.

import SwiftUI

/// Spacing scale on a 4-pt grid. Use these, not magic numbers.
public enum TTSpace {
    public static let xs: CGFloat = 4
    public static let s: CGFloat = 8
    public static let m: CGFloat = 12
    public static let l: CGFloat = 16
    public static let xl: CGFloat = 20
    /// Outer page edge on compact width. Single value used by every screen.
    public static let screenPadding: CGFloat = 16
    /// Default vertical gap between sibling sections.
    public static let sectionSpacing: CGFloat = 16
    /// Default inset inside a card body.
    public static let cardPadding: CGFloat = 16
    /// Vertical gap between adjacent cards in a list.
    /// Bottom breathing room inside modal sheets.
    public static let sheetBottomPadding: CGFloat = 24
}

public enum TTRadius {
    /// The one corner radius in the app. `compactCard`, `control`, `button`,
    /// `small` and `pill` were five more names for this same number 10 — five
    /// ways to say one thing, which reads as a system and behaves as noise.
    public static let card: CGFloat = 10
    /// Genuinely different: chart bars are tighter than cards.
    public static let chartBar: CGFloat = 5
    /// Time strip, legend, day strip and banner.
    public static let floating: CGFloat = 16
}

public enum TTOpacity {
    public static let subtle: Double = 0.08
    public static let tint: Double = 0.10
    public static let light: Double = 0.12
    public static let medium: Double = 0.18
    /// Tinted circular status-symbol background.
    public static let statusSymbolBadge: Double = 0.15
    /// Quiet placeholder symbol foreground.
    public static let quietPlaceholderSymbol: Double = 0.22
    /// An active transport control remains visually solid while preserving the
    /// control border and its pressed-state depth.
    public static let activeControl: Double = 0.92
    /// Inactive progress must still read as a track on a light card. This is
    /// intentionally stronger than decorative chrome, while staying quieter
    /// than the progress value it frames.
    public static let progressTrack: Double = 0.18

    /// An annotation rule inside a plot — heavier than a gridline, lighter than any data mark.
    /// Promoted out of BatteryHealthSection's literal by §3.5.
    public static let reference: Double = 0.35

    /// Static substitute for the indeterminate progress sweep under Reduce Motion. Pausing the
    /// timeline alone would freeze the pulse mid-sweep at an arbitrary opacity; this is the
    /// full-width fill it settles to instead. Promoted out of TTProgressBar's literal by §3.5.
    public static let reducedMotionFill: Double = 0.48
    /// The neutral veil over base cartography: `surfaceRaised` at this opacity, drawn above the map's land
    /// cover and roads and below its labels, the routes and the zone rings.
    public static let mapVeil: Double = 0.50
}

public enum TTLayout {
    /// Maximum content width for full-screen flows (onboarding, overlays).
    /// On iPhone never hit; on iPad it centers content in a readable column.
    public static let contentMaxWidth: CGFloat = 560
    public static let buttonHeight: CGFloat = 48
    public static let tabBarMinHeight: CGFloat = 64
    public static let ctaHorizontalPadding: CGFloat = 16
    public static let ctaVerticalPadding: CGFloat = 8
    public static let minimumTapTarget: CGFloat = 44
    /// Settings and Sync rows are 44 pt tall at the default text size (22 pt line, 11 pt above and below);
    /// iOS 26's own grouped rows are about 50 pt.
    public static let listRowVerticalInset: CGFloat = 11
    /// Round map buttons and the back button.
    public static let floatingButton: CGFloat = 44
    /// Distance from the safe area to floating map chrome.
    public static let mapEdgeInset: CGFloat = TTSpace.m
    /// The smallest drawn height of a single-line bar (the map and day bars, the stop row and the Zones add
    /// capsule). Its background is centred in a layout row of at least `minimumTapTarget`, so the 4 pt above
    /// and below belong to the controls' hit cells.
    public static let compactBarHeight: CGFloat = 36
    /// What a compact bar's background is inset from its 44 pt row at the top and the bottom.
    public static let compactBarInset: CGFloat = (minimumTapTarget - compactBarHeight) / 2
    /// Height of the vertical hairline before Status in a single-row map bar.
    public static let barDivider: CGFloat = 16
    /// Distance from the top safe area to the top row of floating map chrome.
    public static let mapChromeTop: CGFloat = 3
    /// Room kept above the bottom edge for Apple Maps' own logo and "Legal" link, which sit bottom left.
    public static let mapAttributionClearance: CGFloat = 28
    public static let stripBarMaxHeight: CGFloat = 22
    public static let legendWidth: CGFloat = 200
    public static let zoneStroke: CGFloat = 1.5
    public static let zoneStrokeSelected: CGFloat = 3
    /// Full rows the resting Zones list shows before it scrolls in place.
    public static let zonePeekRows = 3
}

public enum TTTabScrollClearance {
    /// Extra space above the live tab-bar safe area. The tab bar itself is
    /// contributed by the system `TabView` safe area, so this must not add
    /// another hardcoded tab-bar height.
    public static let extraAboveTabBar: CGFloat = TTSpace.xl
}
public extension View {
    func ttMinimumTapTarget() -> some View {
        frame(
            minWidth: TTLayout.minimumTapTarget,
            minHeight: TTLayout.minimumTapTarget
        )
        .contentShape(Rectangle())
    }

    func ttMainTabScrollClearance() -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear
                .frame(height: TTTabScrollClearance.extraAboveTabBar)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    func ttMainTabContentColumn() -> some View {
        // Main tabs contain adaptive grids, charts and maps. Use the width
        // proposed by their scroll viewport, including iPad split views and
        // Catalyst windows; the readable-flow cap is for onboarding/overlays.
        frame(maxWidth: .infinity, alignment: .top)
    }
}

/// Canonical typography scale. Every text style in the app should
public enum TTType {
    /// Page header (e.g. "Battery", "Drives"). 34 bold.
    public static let pageTitle = Font.system(.largeTitle, weight: .bold)
    /// Section header inside a tab (e.g. "Battery Health", "Energy Split"). 22 bold.
    public static let section = Font.system(.title2, weight: .bold)
    /// Card title (e.g. "Charging Trend"). 17 semibold.
    public static let cardTitle = Font.system(.headline, weight: .semibold)
    /// White glyph inside a Settings icon tile. A text style, so it scales
    /// like the row text beside it.
    public static let settingsTileGlyph = Font.system(.callout, weight: .semibold)
    /// Settings and modal sheet page title. 28 bold.
    public static let sheetTitle = Font.system(.title, weight: .bold)
    /// Hero values. title semibold, tabular figures.
    public static let heroMetric = Font.system(.title, weight: .semibold).monospacedDigit()
    /// Large standalone icon used in blocking flows. 44 semibold.
    public static let heroSymbol = Font.system(.largeTitle, weight: .semibold)
    /// Compact symbol used in status rows.
    public static let statusSymbol = Font.system(size: 13, weight: .semibold)
    /// Quiet placeholder symbol.
    public static let quietPlaceholderSymbol = Font.system(size: 30, weight: .regular)
    /// Monospaced code snippets. 12 regular.
    public static let code = Font.system(.caption, design: .monospaced, weight: .regular)
    /// Subtitle under card title or page title. 13 medium.
    public static let cardSubtitle = Font.system(.subheadline, weight: .medium)
    /// Big metric values. title2 semibold, tabular figures.
    public static let metricValue = Font.system(.title2, weight: .semibold).monospacedDigit()
    /// Secondary big values. title3 semibold, tabular figures.
    public static let metricSecondaryValue = Font.system(.title3, weight: .semibold).monospacedDigit()
    /// Tile/chip labels and metric titles. 13 medium.
    public static let label = Font.system(.subheadline, weight: .medium)
    /// Emphasized body (e.g. drive location names). 15 semibold.
    public static let bodyEmphasized = Font.system(.body, weight: .semibold)
    /// Standard body text. 15 medium.
    public static let bodyText = Font.system(.body, weight: .medium)
    /// Settings row title and value, regular weight like iOS Settings rows.
    public static let rowTitle = Font.system(.body)
    /// Caption-size meta rows ("date · distance · time"). 12 medium.
    public static let caption = Font.system(.caption, weight: .medium).monospacedDigit()
    /// Smallest readable label, used for confidence/footer text. 11 medium.
    public static let footnote = Font.system(.footnote, weight: .medium)

    /// Period pill title. subheadline semibold, tabular.
    public static let mapPill = Font.system(.subheadline, weight: .semibold).monospacedDigit()
    /// Day count beside the pill title. caption medium, tabular.
    public static let mapPillDetail = Font.system(.caption, weight: .medium).monospacedDigit()
    /// Time strip chips, legend ticks, chart axes. caption2 semibold, tabular.
    public static let stripLabel = Font.system(.caption2, weight: .semibold).monospacedDigit()
    /// Stop row and Status headline. subheadline semibold.
    public static let bannerTitle = Font.system(.subheadline, weight: .semibold)
    /// Stop banner cause line. footnote.
    public static let bannerBody = Font.system(.footnote)
    /// Watch state glyph. title2 semibold.
    public static let watchGlyph = Font.system(.title2, weight: .semibold)
    /// Watch state word. title3 semibold.
    public static let watchState = Font.system(.title3, weight: .semibold)
    /// Watch caption line. footnote, tabular.
    public static let watchCaption = Font.system(.footnote).monospacedDigit()
    /// Watch control label. body semibold.
    public static let watchControl = Font.system(.body, weight: .semibold)
    /// Watch pilot state line. The plain headline text style. Only DesignSystemTests uses it: the visible state word
    /// uses `watchState`, and the long-press diagnostics list uses `pilotDetail`.
    public static let pilotState = Font.headline
    /// Watch pilot detail line, the hidden diagnostics list (`WatchDiagnosticsView`). The plain footnote text style.
    /// Not in docs/design/mockups/watch.html, which shows the status screen only.
    public static let pilotDetail = Font.footnote

    /// Onboarding step title. Dynamic-Type-aware .title2 (22pt) rather than
    /// .largeTitle (34pt): step titles sit above grouped rows and a step indicator,
}

public struct TTCard<Content: View>: View {
    var padding: CGFloat
    var radius: CGFloat
    let content: () -> Content

    public init(
        padding: CGFloat = TTSpace.cardPadding,
        radius: CGFloat = TTRadius.card,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.padding = padding
        self.radius = radius
        self.content = content
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)

        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(TTUI.cardFill, in: shape)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(TTUI.hairline, lineWidth: 0.5)
            }
    }
}

public struct TTSectionTitle: View {
    let title: LocalizedStringKey

    public init(_ title: LocalizedStringKey) {
        self.title = title
    }

    public var body: some View {
        Text(title)
            .font(TTType.section)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, TTSpace.screenPadding)
            .accessibilityAddTraits(.isHeader)
    }
}

public struct TTUppercaseSectionTitle: View {
    let title: LocalizedStringKey

    public init(_ title: LocalizedStringKey) {
        self.title = title
    }

    public var body: some View {
        Text(title)
            .font(TTType.label)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, TTSpace.screenPadding + 4)
            .accessibilityAddTraits(.isHeader)
    }
}

public struct TTEmptyState: View {
    let title: LocalizedStringKey
    var message: LocalizedStringKey?
    var systemImage: String
    var tint: Color = TTUI.blue

    public init(title: LocalizedStringKey, message: LocalizedStringKey? = nil, systemImage: String, tint: Color = TTUI.blue) {
        self.title = title
        self.message = message
        self.systemImage = systemImage
        self.tint = tint
    }

    public var body: some View {
        TTCard {
            HStack(alignment: .top, spacing: TTSpace.m) {
                Image(systemName: systemImage)
                    .font(TTType.cardTitle)
                    .foregroundStyle(tint)
                    .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: TTSpace.xs) {
                    Text(title)
                        .font(TTType.bodyText)
                    if let message {
                        Text(message)
                            .font(TTType.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, TTSpace.screenPadding)
    }
}

/// An iOS Settings icon tile: a continuous rounded square filled with a system
public struct TTPill: View {
    private let text: LocalizedStringKey?
    private let verbatimText: String?
    var tint: Color = .gray
    var filled: Bool = false

    public init(text: LocalizedStringKey, tint: Color = .gray, filled: Bool = false) {
        self.text = text
        self.verbatimText = nil
        self.tint = tint
        self.filled = filled
    }

    public init(verbatimText: String, tint: Color = .gray, filled: Bool = false) {
        self.text = nil
        self.verbatimText = verbatimText
        self.tint = tint
        self.filled = filled
    }

    public var body: some View {
        Group {
            if let verbatimText {
                Text(verbatim: verbatimText)
            } else if let text {
                Text(text)
            }
        }
            .font(TTType.caption)
            .foregroundStyle(filled ? .white : tint)
            .padding(.horizontal, TTSpace.s + 3)
            .padding(.vertical, TTSpace.xs + 2)
            .background {
                if filled {
                    RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous).fill(tint)
                } else {
                    RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous).fill(tint.opacity(TTOpacity.tint))
                }
            }
    }
}
public struct GlassCardModifier: ViewModifier {
    var padding: CGFloat = TTSpace.cardPadding
    var stableFill: Bool = false

    public init(padding: CGFloat = TTSpace.cardPadding, stableFill: Bool = false) {
        self.padding = padding
        self.stableFill = stableFill
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: TTRadius.card, style: .continuous)

        content
            .padding(padding)
            .background(stableFill ? TTUI.cardFill : TTUI.secondaryFill, in: shape)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(TTUI.hairline, lineWidth: 0.5)
            }
    }
}

public extension View {
    func glassCard(padding: CGFloat = TTSpace.cardPadding, stableFill: Bool = false) -> some View {
        modifier(GlassCardModifier(padding: padding, stableFill: stableFill))
    }
}

public enum TTUI {
    public static let compactTileMinHeight: CGFloat = 78
    public static let compactTileHorizontalPadding: CGFloat = 14
    public static let hairline = Color.hairline
    public static let blue = Color.trackexAccent

    /// The one sanctioned material. On watchOS, where `Material` is limited, it
    /// falls back to a solid fill through `barSurfaceStyle`.
    public static let barSurface: Material = .regularMaterial

    // Dark-only surfaces, the same on every platform.
    public static let groupedBackground = Color.surfaceBase
    public static let cardFill = Color.surfaceRaised
    public static let secondaryFill = Color.surfaceControl
    public static let systemBackground = Color.surfaceBase
}

public extension View {
    /// A bar surface: the system material where it exists, a solid fill on watchOS.
    @ViewBuilder
    func ttBarSurface() -> some View {
        #if os(watchOS)
        background(TTUI.cardFill)
        #else
        background(TTUI.barSurface)
        #endif
    }
}
