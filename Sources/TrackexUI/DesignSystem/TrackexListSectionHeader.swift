import SwiftUI

/// The heading of a grouped list section (Import, Watch, Sync): magra's section header, `MagraType.section` in
/// the primary ink and sentence case, as `MagraSection` draws it. Use it as a `Section` header or above a card.
public struct TrackexListSectionHeader: View {
    let title: String

    public init(_ title: String) {
        self.title = title
    }

    public var body: some View {
        Text(title)
            .font(MagraType.section)
            .foregroundStyle(Color.primary)
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }
}
