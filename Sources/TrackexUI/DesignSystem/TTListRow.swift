import SwiftUI

public extension View {
    /// A grouped-list row on `surfaceRaised` at the standard 44 pt height.
    func ttListRow() -> some View {
        listRowBackground(Color.surfaceRaised)
            .listRowInsets(.vertical, TTLayout.listRowVerticalInset)
    }

    /// Lets rows in a list or form shrink to the standard height (the system minimum is taller).
    func ttListRowHeight() -> some View {
        environment(\.defaultMinListRowHeight, TTLayout.minimumTapTarget)
    }
}
