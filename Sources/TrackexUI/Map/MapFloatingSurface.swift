import SwiftUI

extension View {
    /// A floating surface over the map: the sanctioned bar material with a hairline border, or
    /// `surfaceRaised` when Reduce Transparency is on.
    func mapFloatingSurface<S: InsettableShape>(_ shape: S) -> some View {
        modifier(MapFloatingSurface(shape: shape))
    }
}

private struct MapFloatingSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        Group {
            if reduceTransparency {
                content.background(Color.surfaceRaised, in: shape)
            } else {
                content.background(TTUI.barSurface, in: shape)
            }
        }
        .overlay { shape.strokeBorder(TTUI.hairline, lineWidth: 0.5) }
    }
}
