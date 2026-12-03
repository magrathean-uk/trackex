// Source: teslatlas-service (app/Teslatlas/UI/DesignSystem/TeslatlasPremiumUI.swift), AGPL-3.0-only, pruned.

import SwiftUI

// Trackex's own tokens: only what the magra kit has no token for (map chrome, zones, the Watch faces and the
// tabular figure styles). Space, the card radius, the tap target, the motion ladder and the shared text styles
// are magra's (`MagraSpace`, `MagraRadius`, `MagraLayout`, `MagraDuration`, `MagraType`; on watchOS the
// mirror in `WatchDesignTokens.swift`).

/// magra's ink roles where the kit is linked (iOS, macOS); the Watch colour roles where it is not (watchOS),
/// so shared views name one set of roles.
enum TrackexInk {
    #if os(watchOS)
    static let text = Color.textPrimary
    static let text2 = Color.textSecondary
    static let card = Color.surfaceRaised
    static let hairline = Color.hairline
    static let grid = Color.secondary.opacity(0.18)
    #else
    static let text = MagraColor.text
    static let text2 = MagraColor.text2
    static let card = MagraColor.card
    static let hairline = MagraColor.hairline
    static let grid = MagraColor.grid
    #endif
}

public enum TrackexOpacity {
    public static let subtle: Double = 0.08
    public static let light: Double = 0.12
    /// An active transport control remains visually solid while preserving the
    /// control border and its pressed-state depth.
    public static let activeControl: Double = 0.92
    /// An annotation rule inside a plot: heavier than a gridline, lighter than any data mark.
    public static let reference: Double = 0.35
    /// The neutral veil over base cartography: `surfaceRaised` at this opacity, drawn above the map's land
    /// cover and roads and below its labels, the routes and the zone rings.
    public static let mapVeil: Double = 0.50
}

public enum TrackexLayout {
    /// Settings and Sync rows are 44 pt tall at the default text size (22 pt line, 11 pt above and below);
    /// iOS 26's own grouped rows are about 50 pt.
    public static let listRowVerticalInset: CGFloat = 11
    /// Round map buttons and the back button.
    public static let floatingButton: CGFloat = 44
    /// Distance from the safe area to floating map chrome.
    public static let mapEdgeInset: CGFloat = MagraSpace.m
    /// The smallest drawn height of a single-line bar (the map and day bars, the stop row and the Zones add
    /// capsule). Its background is centred in a layout row of at least `minimumTapTarget`, so the 4 pt above
    /// and below belong to the controls' hit cells.
    public static let compactBarHeight: CGFloat = 36
    /// What a compact bar's background is inset from its 44 pt row at the top and the bottom.
    public static let compactBarInset: CGFloat = (MagraLayout.minimumTapTarget - compactBarHeight) / 2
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

public enum TrackexTabScrollClearance {
    /// Extra space above the live tab-bar safe area. The tab bar itself is
    /// contributed by the system `TabView` safe area, so this must not add
    /// another hardcoded tab-bar height.
    public static let extraAboveTabBar: CGFloat = MagraSpace.xl
}

public extension View {
    func trackexMinimumTapTarget() -> some View {
        frame(
            minWidth: MagraLayout.minimumTapTarget,
            minHeight: MagraLayout.minimumTapTarget
        )
        .contentShape(Rectangle())
    }

    func trackexMainTabScrollClearance() -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            Color.clear
                .frame(height: TrackexTabScrollClearance.extraAboveTabBar)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    func trackexMainTabContentColumn() -> some View {
        // Main tabs contain adaptive grids, charts and maps. Use the width
        // proposed by their scroll viewport, including iPad split views and
        // Catalyst windows; the readable-flow cap is for onboarding/overlays.
        frame(maxWidth: .infinity, alignment: .top)
    }

    /// A bar surface: the system material where it exists, a solid fill on watchOS.
    @ViewBuilder
    func trackexBarSurface() -> some View {
        #if os(watchOS)
        background(Color.surfaceRaised)
        #else
        background(Material.regularMaterial)
        #endif
    }
}

/// The text styles magra has no token for. Every style showing figures is tabular (`.monospacedDigit()`).
public enum TrackexType {
    /// Hero values. title semibold, tabular figures.
    public static let heroMetric = Font.system(.title, weight: .semibold).monospacedDigit()
    /// Large standalone icon used in blocking flows.
    public static let heroSymbol = Font.system(.largeTitle, weight: .semibold)
    /// Big metric values. title2 semibold, tabular figures.
    public static let metricValue = Font.system(.title2, weight: .semibold).monospacedDigit()
    /// Secondary big values. title3 semibold, tabular figures.
    public static let metricSecondaryValue = Font.system(.title3, weight: .semibold).monospacedDigit()
    /// Settings row title and value, regular weight like iOS Settings rows.
    public static let rowTitle = Font.system(.body)
    /// Caption-size meta rows ("date · distance · time"), tabular.
    public static let caption = Font.system(.caption, weight: .medium).monospacedDigit()
    /// Authored helper and footer text at the caption floor.
    public static let footnote = Font.system(.caption, weight: .medium)

    /// Period pill title. subheadline semibold, tabular.
    public static let mapPill = Font.system(.subheadline, weight: .semibold).monospacedDigit()
    /// Day count beside the pill title. caption medium, tabular.
    public static let mapPillDetail = Font.system(.caption, weight: .medium).monospacedDigit()
    /// Authored time strip and legend labels, tabular.
    public static let stripLabel = Font.system(.caption, weight: .semibold).monospacedDigit()
    /// Compact tick labels in a measured chart scale.
    public static let axisLabel = Font.system(.caption, weight: .medium).monospacedDigit()
    /// Stop row and Status headline. subheadline semibold.
    public static let bannerTitle = Font.system(.subheadline, weight: .semibold)
    /// Explanation for an authored status or error.
    public static let bannerBody = Font.caption
    /// Watch state glyph. title2 semibold.
    public static let watchGlyph = Font.system(.title2, weight: .semibold)
    /// Watch state word. title3 semibold.
    public static let watchState = Font.system(.title3, weight: .semibold)
    /// Watch caption line, tabular.
    public static let watchCaption = Font.caption.monospacedDigit()
    /// Watch control label. body semibold.
    public static let watchControl = Font.system(.body, weight: .semibold)
    /// Watch pilot state line. The plain headline text style. Only DesignSystemTests uses it: the visible state word
    /// uses `watchState`, and the long-press diagnostics list uses `pilotDetail`.
    public static let pilotState = Font.headline
    /// Watch pilot detail in the diagnostics list (`WatchDiagnosticsView`).
    public static let pilotDetail = Font.caption
}
