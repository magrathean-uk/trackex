import SwiftUI
#if !os(watchOS)
import MagraUI
#endif

public extension View {
    /// A grouped-list row on the magra card fill at the standard 44 pt height.
    func trackexListRow() -> some View {
        #if os(watchOS)
        let fill = Color.surfaceRaised
        #else
        let fill = MagraColor.card
        #endif
        return listRowBackground(fill)
            .listRowInsets(.vertical, TrackexLayout.listRowVerticalInset)
    }

    /// Lets rows in a list or form shrink to the standard height (the system minimum is taller).
    func trackexListRowHeight() -> some View {
        environment(\.defaultMinListRowHeight, MagraLayout.minimumTapTarget)
    }
}
