import CoreGraphics

/// Build 13 tab layout tokens (docs/design/DESIGN.md, "Space, shape and motion").
public extension TrackexLayout {
    /// The square route thumbnail in a Days row; the route keeps an 8 pt clear inset.
    static let dayThumbnail: CGFloat = 52
    /// The rounded symbol tile at the start of a Settings row.
    static let settingsIconSize: CGFloat = 30
    /// The leading column a Settings row reserves for its tile, also when title and value stack.
    static let settingsIconColumn: CGFloat = 34
    /// The smallest Settings row; rows grow beyond it with their text.
    static let settingsRowMinHeight: CGFloat = 52
}
