import SwiftUI

public extension View {
    /// A floating surface over a map: the sanctioned bar material with a 0.5 pt hairline border, or opaque
    /// `TrackexInk.card` with the same border when Reduce Transparency is on.
    ///
    /// `verticalInset` draws the surface that far inside the view's own frame at the top and bottom, so a
    /// single-line bar keeps 44 pt hit cells while its background is only `TrackexLayout.compactBarHeight` tall.
    func trackexFloatingSurface<S: InsettableShape>(_ shape: S, verticalInset: CGFloat = 0) -> some View {
        modifier(TrackexFloatingSurfaceModifier(shape: shape, verticalInset: verticalInset))
    }
}

/// The UI tests' stand-in for the Reduce Transparency setting, which a launch cannot set: the app launched
/// with this argument draws its floating surfaces opaque, so the design capture shows that treatment. Debug
/// builds only: a release build ignores the argument.
public enum TrackexReduceTransparencyOverride {
    public static let uiTestArgument = "-trackexUITestReduceTransparency"
    static let isOn = isOn(arguments: ProcessInfo.processInfo.arguments)

    static func isOn(arguments: [String]) -> Bool {
        #if DEBUG
        arguments.contains(uiTestArgument)
        #else
        false
        #endif
    }
}

private struct TrackexFloatingSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let verticalInset: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        content.background {
            Group {
                if reduceTransparency || TrackexReduceTransparencyOverride.isOn {
                    shape.fill(TrackexInk.card)
                } else {
                    shape.fill(Material.regularMaterial)
                }
            }
            .overlay { shape.strokeBorder(TrackexInk.hairline, lineWidth: MagraLayout.hairlineWidth) }
            .padding(.vertical, verticalInset)
        }
    }
}
