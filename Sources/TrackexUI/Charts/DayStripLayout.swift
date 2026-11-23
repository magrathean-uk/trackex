import CoreGraphics

/// The day strip's vertical budget (docs/design/DESIGN.md, "Day view"): the map is fitted clear of the
/// strip at its measured height, and the expanded body scrolls once the strip would reach the top chrome.
public enum DayStripLayout {
    /// Smallest scrolling body, so a very short screen still shows something of the chart.
    public static let minimumBodyHeight: CGFloat = 120
    /// Gap kept between the strip and the map's own logo above it.
    public static let attributionGap: CGFloat = TTSpace.s

    /// The map's bottom clearance for a strip of `stripHeight`: the strip, its distance from the screen
    /// edge and a small gap, so MapKit's logo and "Legal" link sit above the strip.
    public static func clearance(stripHeight: CGFloat) -> CGFloat {
        stripHeight + TTLayout.dayStripBottomInset + attributionGap
    }

    /// The tallest the expanded body may be: what is left of the screen under the top chrome after the
    /// strip's own handle, padding and spacing. Never below `minimumBodyHeight`.
    public static func maxBodyHeight(screenHeight: CGFloat, handleHeight: CGFloat, topClearance: CGFloat) -> CGFloat {
        let stripChrome = TTSpace.s + TTSpace.l + TTSpace.m  // top padding, bottom padding, handle-to-body spacing
        let room = screenHeight - topClearance - clearance(stripHeight: 0) - stripChrome - handleHeight
        return max(minimumBodyHeight, room)
    }
}
