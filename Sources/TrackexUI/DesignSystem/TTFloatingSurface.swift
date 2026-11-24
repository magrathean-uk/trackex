import SwiftUI

public extension View {
    /// A floating surface over a map: the sanctioned bar material with a 0.5 pt hairline border, or opaque
    /// `surfaceRaised` with the same border when Reduce Transparency is on.
    ///
    /// `verticalInset` draws the surface that far inside the view's own frame at the top and bottom, so a
    /// single-line bar keeps 44 pt hit cells while its background is only `TTLayout.compactBarHeight` tall.
    func ttFloatingSurface<S: InsettableShape>(_ shape: S, verticalInset: CGFloat = 0) -> some View {
        modifier(TTFloatingSurfaceModifier(shape: shape, verticalInset: verticalInset))
    }
}

/// The UI tests' stand-in for the Reduce Transparency setting, which a launch cannot set: the app launched
/// with this argument draws its floating surfaces opaque, so the design capture shows that treatment.
public enum TTReduceTransparencyOverride {
    public static let uiTestArgument = "-trackexUITestReduceTransparency"
    static let isOn = ProcessInfo.processInfo.arguments.contains(uiTestArgument)
}

private struct TTFloatingSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let verticalInset: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content.background {
            Group {
                if reduceTransparency || TTReduceTransparencyOverride.isOn {
                    shape.fill(Color.surfaceRaised)
                } else {
                    shape.fill(TTUI.barSurface)
                }
            }
            .overlay { shape.strokeBorder(TTUI.hairline, lineWidth: 0.5) }
            .padding(.vertical, verticalInset)
        }
    }
}
