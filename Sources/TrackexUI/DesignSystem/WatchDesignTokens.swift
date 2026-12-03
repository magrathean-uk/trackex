import SwiftUI

/// Shared roles for the Watch interface. These do not depend on the iOS-only MagraUI package.
public enum WatchDesignTokens {
    public static let ground = Color.surfaceBase
    public static let card = Color.surfaceRaised
    public static let text = Color.textPrimary
    public static let secondaryText = Color.textSecondary
    public static let accent = Color.trackexAccent
    public static let body = Font.body
    public static let caption = Font.caption
    public static let heading = Font.headline
    public static let acknowledge: Double = 0.2
    public static let swap: Double = 0.3
    public static let value: Double = 0.35
    public static let reduced: Double = 0.12
}
