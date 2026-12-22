import SwiftUI

public extension View {
    /// A control floating over a map (speed key, Day notices, Zones panel, Show My Routes): the system's regular
    /// Liquid Glass in `shape`. The system adapts it to Reduce Transparency and Increase Contrast. `interactive`
    /// lets the glass answer touches, for a surface that is itself one control.
    ///
    /// `verticalInset` draws the surface that far inside the view's own frame at the top and bottom, so a
    /// single-line bar keeps 44 pt hit cells while its glass is only `TrackexLayout.compactBarHeight` tall.
    func trackexFloatingSurface<S: Shape>(_ shape: S, verticalInset: CGFloat = 0, interactive: Bool = false) -> some View {
        modifier(TrackexFloatingSurfaceModifier(shape: shape, verticalInset: verticalInset, interactive: interactive))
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

private struct TrackexFloatingSurfaceModifier<S: Shape>: ViewModifier {
    let shape: S
    let verticalInset: CGFloat
    let interactive: Bool

    func body(content: Content) -> some View {
        if TrackexReduceTransparencyOverride.isOn {
            content.background { shape.fill(TrackexInk.card).padding(.vertical, verticalInset) }
        } else if verticalInset == 0 {
            content.glassEffect(.regular.interactive(interactive), in: shape)
        } else {
            content.background {
                Color.clear
                    .glassEffect(.regular.interactive(interactive), in: shape)
                    .padding(.vertical, verticalInset)
            }
        }
    }
}
