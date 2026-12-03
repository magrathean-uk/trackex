import SwiftUI

/// The heading of a grouped list section (Settings, Import, Sync): `footnote` in capitals with a
/// little tracking, `textSecondary` (tokens.css `.list .sec`). Use it as a `Section` header.
public struct TrackexListSectionHeader: View {
    let title: String

    public init(_ title: String) {
        self.title = title
    }

    /// Letter spacing of the capitals (tokens.css: 0.2 px).
    public static let tracking: CGFloat = 0.2

    public var body: some View {
        Text(title)
            .font(TrackexType.footnote)
            .textCase(.uppercase)
            .tracking(Self.tracking)
            .foregroundStyle(Color.textSecondary)
            .accessibilityAddTraits(.isHeader)
    }
}
