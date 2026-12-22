import SwiftUI

// The app's buttons are the system's own (HIG "Buttons", iOS 26 and later): the platform draws their shape,
// glass, press, focus and disabled states, and sizes them with Dynamic Type. These helpers only choose the
// style, the size and the tint (docs/design/DESIGN.md, "Accent, route and status").
public extension View {
    /// The one filled action on a screen (N3): prominent glass in the icon amber (`trackexAccent`) with
    /// `onFill` ink in both appearances, large and full width.
    func trackexPrimaryAction() -> some View {
        foregroundStyle(Color.onFill)
            .buttonStyle(.glassProminent)
            .tint(Color.trackexAccent)
            .controlSize(.large)
            .buttonSizing(.flexible)
    }

    /// A secondary action in content: the system's bordered button at the large size. `tint` is a status colour
    /// only where the action answers that status (Try Again after a failure takes the danger colour).
    func trackexSecondaryAction(tint: Color? = nil, fullWidth: Bool = false) -> some View {
        buttonStyle(.bordered)
            .controlSize(.large)
            .buttonSizing(fullWidth ? .flexible : .automatic)
            .tint(tint)
    }

    /// A control floating over a map or another rich background: the system's glass button.
    func trackexFloatingAction() -> some View {
        buttonStyle(.glass)
            .controlSize(.large)
    }
}
