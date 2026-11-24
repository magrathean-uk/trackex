#if os(iOS) || os(macOS)
import SwiftUI

/// The round speed button over the map: off, a `speedometer` glyph on the floating surface; on, an
/// accent fill with an `onFill` glyph. It switches the routes between the glow and speed colours.
public struct MapSpeedButton: View {
    @Binding var isOn: Bool

    public init(isOn: Binding<Bool>) { _isOn = isOn }

    public var body: some View {
        Button { isOn.toggle() } label: {
            Image(systemName: "speedometer")
                .font(TTType.bodyText)
                .foregroundStyle(isOn ? Color.onFill : Color.textPrimary)
                .frame(width: TTLayout.floatingButton, height: TTLayout.floatingButton)
                .background { if isOn { Circle().fill(Color.trackexAccent) } }
                .modifier(OffSurface(isOn: isOn))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Speed colours")
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("map.speed")
    }

    private struct OffSurface: ViewModifier {
        let isOn: Bool

        func body(content: Content) -> some View {
            if isOn { content } else { content.ttFloatingSurface(Circle()) }
        }
    }
}
#endif
