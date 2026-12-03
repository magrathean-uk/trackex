import SwiftUI

/// The capsule buttons of the secondary screens (docs/design/mockups/screens.html): the accent capsule for
/// the one primary action and the `surfaceControl` capsule for secondary ones such as Paste and Scan.
public struct CapsuleButtonStyle: ButtonStyle {
    public enum Kind { case accent, control }
    /// The capsule, or magra's 10 pt card corner (`MagraRadius.card`).
    public enum Corners { case capsule, card }

    public let kind: Kind
    public let height: CGFloat
    private let corners: Corners
    @Environment(\.isEnabled) private var isEnabled

    public init(kind: Kind = .accent, height: CGFloat = MagraLayout.buttonHeight, corners: Corners = .capsule) {
        self.kind = kind
        self.height = height
        self.corners = corners
    }

    public func makeBody(configuration: Configuration) -> some View {
        let shape = corners == .card
            ? AnyShape(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
            : AnyShape(Capsule())
        return configuration.label
            .font(MagraType.bodyEmphasized)
            .foregroundStyle(isEnabled ? (kind == .accent ? Color.onFill : Color.textPrimary) : Color.textSecondary)
            .frame(maxWidth: .infinity, minHeight: height)
            .background(isEnabled && kind == .accent ? Color.trackexAccent : Color.surfaceControl, in: shape)
            .contentShape(shape)
            .opacity(isEnabled && configuration.isPressed ? TrackexOpacity.activeControl : 1)
    }
}
