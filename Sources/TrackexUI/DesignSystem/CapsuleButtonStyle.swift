import SwiftUI

/// The capsule buttons of the secondary screens (docs/design/mockups/screens.html): the accent capsule for
/// the one primary action and the `surfaceControl` capsule for secondary ones such as Paste and Scan.
public struct CapsuleButtonStyle: ButtonStyle {
    public enum Kind { case accent, control }

    public let kind: Kind
    public let height: CGFloat
    @Environment(\.isEnabled) private var isEnabled

    public init(kind: Kind = .accent, height: CGFloat = TTLayout.buttonHeight) {
        self.kind = kind
        self.height = height
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(TTType.bodyEmphasized)
            .foregroundStyle(isEnabled ? (kind == .accent ? Color.onFill : Color.textPrimary) : Color.textSecondary)
            .frame(maxWidth: .infinity, minHeight: height)
            .background(isEnabled && kind == .accent ? Color.trackexAccent : Color.surfaceControl, in: Capsule())
            .contentShape(Capsule())
            .opacity(isEnabled && configuration.isPressed ? TTOpacity.activeControl : 1)
    }
}
