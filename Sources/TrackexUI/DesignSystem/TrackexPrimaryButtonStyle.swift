#if !os(watchOS)
import SwiftUI

/// The filled primary action (docs/design/DESIGN.md, "Accent, route and status", N3): `trackexAccent` (#FFA845)
/// with `onFill` ink in both appearances, the amber of the icon and the route. magra's own primary derives its
/// fill from the accent pair, whose light half (#AA5A00) must carry white ink and reads brown beside the icon;
/// plain text actions keep that darker ink in light. Same metrics as `MagraPrimaryButtonStyle`: 48 pt, full
/// width, the card corner. Disabled: text-2 on the disabled fill.
public struct TrackexPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(MagraType.cardTitle)
            .frame(maxWidth: .infinity, minHeight: MagraLayout.buttonHeight)
            .foregroundStyle(isEnabled ? Color.onFill : MagraColor.text2)
            .background(isEnabled ? Color.trackexAccent : MagraColor.disabledFill)
            // Pressed deepens the fill a little, as magra's primary does, rather than fading it.
            .overlay(Color.onFill.opacity(configuration.isPressed && isEnabled ? MagraOpacity.tint : 0))
            .clipShape(RoundedRectangle(cornerRadius: MagraRadius.card, style: .continuous))
            .animation(MagraMotion.acknowledge(reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}
#endif
