import SwiftUI

public extension View {
    /// A grouped-list row on `surfaceRaised` at the standard 44 pt height.
    func trackexListRow() -> some View {
        listRowBackground(Color.surfaceRaised)
            .listRowInsets(.vertical, TrackexLayout.listRowVerticalInset)
    }

    /// Lets rows in a list or form shrink to the standard height (the system minimum is taller).
    func trackexListRowHeight() -> some View {
        environment(\.defaultMinListRowHeight, MagraLayout.minimumTapTarget)
    }
}
