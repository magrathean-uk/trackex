import CoreGraphics

/// Layout arithmetic for the Zones screen, kept apart from the view so it can be tested.
public enum ZonesLayout {
    /// The most of the height under the bar the Zones panel may take, at every text size; its list or
    /// editor scrolls inside beyond that, so the map keeps the rest (compact review, AX5 on iPhone SE).
    public static let panelMaxFraction: CGFloat = 0.5

    /// The tallest the Zones panel may be: `panelMaxFraction` of the container under the bar,
    /// whole points, at every text size.
    public static func panelCap(containerHeight: CGFloat) -> CGFloat {
        max(0, (containerHeight * panelMaxFraction).rounded(.down))
    }

    /// The bottom padding of the 44 pt "Add zone here" cell in the map's coordinates (the map runs under the
    /// bar and the home indicator). It sits above the panel and Apple's logo and "Legal" link, with 8 pt
    /// between, but its drawn capsule never rises closer than 8 pt to the bar, however tall the cell grows.
    /// - Parameters:
    ///   - panelHeight: the panel's height above the bottom safe area.
    ///   - mapHeight: the map's full height, bar and home indicator included.
    ///   - top: the bar's bottom edge in the map (the top safe area).
    ///   - bottom: the bottom safe area.
    ///   - cellHeight: the cell's measured height.
    public static func addHereBottomPadding(
        panelHeight: CGFloat, mapHeight: CGFloat, top: CGFloat, bottom: CGFloat, cellHeight: CGFloat
    ) -> CGFloat {
        let wanted = panelHeight + bottom + TrackexLayout.mapAttributionClearance + MagraSpace.s - TrackexLayout.compactBarInset
        let highest = mapHeight - top - MagraSpace.s + TrackexLayout.compactBarInset - cellHeight
        return max(0, min(wanted, highest))
    }
}
