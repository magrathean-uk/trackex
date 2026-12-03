import SwiftUI

// magra on every Trackex platform. The MagraUI package (magra/app/MagraUI, the product's adopted copy) supports
// iOS and macOS, not watchOS. TrackexUI re-exports it where it exists, so iPhone code and the tests use the kit's
// own `MagraSpace`, `MagraType`, `MagraCard` and the rest. On watchOS the same token names resolve to the
// watch-safe mirror below, so code shared with the Watch compiles unchanged. The mirror carries only tokens,
// never components, and `DesignSystemTests` checks every mirrored value against the kit.

#if os(watchOS)
public typealias MagraSpace = WatchMagraSpace
public typealias MagraRadius = WatchMagraRadius
public typealias MagraLayout = WatchMagraLayout
public typealias MagraOpacity = WatchMagraOpacity
public typealias MagraDuration = WatchMagraDuration
public typealias MagraType = WatchMagraType
#else
@_exported import MagraUI
#endif

/// magra space (MagraSpace), mirrored for watchOS.
public enum WatchMagraSpace {
    public static let xs: CGFloat = 4
    public static let s: CGFloat = 8
    public static let m: CGFloat = 12
    public static let l: CGFloat = 16
    public static let xl: CGFloat = 20
    public static let screenPadding: CGFloat = 16
    public static let sectionSpacing: CGFloat = 16
    public static let cardPadding: CGFloat = 16
    public static let tileGrid: CGFloat = 12
    public static let sheetBottomPadding: CGFloat = 24
    public static let stack: CGFloat = 2
    public static let heroSpacing: CGFloat = 24
}

/// magra radii (MagraRadius), mirrored for watchOS.
public enum WatchMagraRadius {
    public static let card: CGFloat = 10
    public static let chartBar: CGFloat = 5
    public static let settingsTile: CGFloat = 7
}

/// The magra layout tokens Trackex shares with the Watch (MagraLayout).
public enum WatchMagraLayout {
    public static let minimumTapTarget: CGFloat = 44
    public static let buttonHeight: CGFloat = 48
    public static let rowMinHeight: CGFloat = 44
    public static let contentMaxWidth: CGFloat = 560
    public static let hairlineWidth: CGFloat = 0.5
}

/// The magra opacities Trackex shares with the Watch (MagraOpacity).
public enum WatchMagraOpacity {
    public static let tint: Double = 0.10
    public static let medium: Double = 0.18
    public static let pressShift: Double = 0.16
    public static let reducedMotionFill: Double = 0.48
}

/// The magra motion ladder (MagraDuration): acknowledge, swap, value, plus the Reduce Motion fade and the one
/// deliberate dwell.
public enum WatchMagraDuration {
    public static let acknowledge: Double = 0.20
    public static let swap: Double = 0.30
    public static let value: Double = 0.35
    public static let showcase: Double = 0.60
    public static let reducedFade: Double = 0.12
    public static let busyMinimum: Duration = .milliseconds(350)
    public static let confirmation: Duration = .milliseconds(300)
}

/// magra type (MagraType), mirrored for watchOS. Text styles only, so Dynamic Type applies.
public enum WatchMagraType {
    public static let pageTitle = Font.system(.largeTitle, weight: .bold)
    public static let sheetTitle = Font.system(.title, weight: .bold)
    public static let section = Font.system(.title2, weight: .bold)
    public static let cardTitle = Font.system(.headline, weight: .semibold)
    public static let body = Font.system(.body, weight: .medium)
    public static let bodyEmphasized = Font.system(.body, weight: .semibold)
    public static let subtitle = Font.system(.subheadline, weight: .medium)
    public static let label = Font.system(.subheadline, weight: .medium)
    public static let caption = Font.system(.caption, weight: .medium)
    public static let footnote = Font.system(.footnote, weight: .medium)
    public static let code = Font.system(.caption, design: .monospaced)
}

/// magra colour roles for the Watch, at the kit's dark values (watchOS is always dark): the ground is OLED
/// black, cards and wells the kit's dark card and well, text the kit's primary ink, and text2, text3, status and
/// on-accent ink the kit's dark roles. The accent is the product accent's dark value (`magra.config.json`, the
/// TrackexAccent set). The values live in the Watch* colour sets; `MagraAdoptionTests.watchColourRolesMatchTheKit`
/// checks them against the kit.
public enum WatchColorRoles {
    public static let ground = Color("WatchGround", bundle: .module)
    public static let card = Color("WatchCard", bundle: .module)
    public static let well = Color("WatchWell", bundle: .module)
    /// The kit's text role: primary ink (white on the always-dark Watch).
    public static let text = Color.primary
    public static let text2 = Color("WatchText2", bundle: .module)
    /// Marks only, never essential text.
    public static let text3 = Color("WatchText3", bundle: .module)
    /// The kit's hairline: primary ink at 8%.
    public static let hairline = Color.primary.opacity(0.08)
    public static let accent = Color.trackexAccent
    /// Ink on an accent or danger fill.
    public static let onAccent = Color("WatchOnAccent", bundle: .module)
    public static let success = Color("WatchSuccess", bundle: .module)
    public static let warning = Color("WatchWarning", bundle: .module)
    public static let danger = Color("WatchDanger", bundle: .module)
}
