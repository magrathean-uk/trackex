import SwiftUI
import TrackexCore
import TrackexUI

// The first-run pager's own pieces: the header that stays put and the full-width page slide under it
// (`OnboardingView`).

/// Back and the progress in the system navigation bar: Back is the bar's own glass button at its leading end, the
/// progress its title. In the flow `OnboardingView` sets it once, so it stays put while the pages slide; Back
/// changes with the page and the progress advances.
struct OnboardingToolbar: ToolbarContent {
    let progress: OnboardingProgress
    let back: (@MainActor () -> Void)?
    let busy: Bool

    var body: some ToolbarContent {
        if let back {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: back) {
                    Label("Back", systemImage: "chevron.backward")
                }
                .disabled(busy)
                .accessibilityIdentifier("onboarding.back")
            }
        }
        ToolbarItem(placement: .principal) {
            OnboardingProgressBar(progress: progress)
        }
    }
}

/// How first run moves between pages (docs/design/DESIGN.md, "First run"): the whole page slides a full width,
/// the next one in from the trailing edge while the last one leaves by the leading edge, and the other way on
/// Back, under a header that stays put. Reduce Motion cross-fades. The travel is resolved from the leading edge,
/// so a right-to-left language mirrors it. The rules are `SetupPageTravel`'s, tested in the package.
enum OnboardingPageMotion {
    typealias Role = SetupPageTravel.Role

    /// The page's offset in page widths at the start (incoming) or end (outgoing) of a move, positive to the right.
    static func offset(_ role: Role, _ direction: OnboardingFlowState.Direction, rightToLeft: Bool = false) -> CGFloat {
        CGFloat(SetupPageTravel.offset(role, forward: direction == .forward, rightToLeft: rightToLeft))
    }

    /// The page transition. The direction is read from the coordinator when the move starts, not when the
    /// outgoing page was last drawn, so a Back after a forward move leaves by the trailing edge.
    @MainActor static func transition(
        reduceMotion: Bool, rightToLeft: Bool, coordinator: OnboardingCoordinator
    ) -> AnyTransition {
        reduceMotion ? .opacity : AnyTransition(OnboardingPageSlide(coordinator: coordinator, rightToLeft: rightToLeft))
    }

    @MainActor static func animation(reduceMotion: Bool) -> Animation? {
        TrackexMotion.pageSlide(reduceMotion: reduceMotion)
    }

    /// Whether a released edge swipe goes Back (see `SetupPageTravel.completes`); the values are screen
    /// translations, positive to the right.
    static func swipeCompletes(
        translation: CGFloat, predicted: CGFloat, width: CGFloat, rightToLeft: Bool = false
    ) -> Bool {
        SetupPageTravel.completes(
            travel: SetupPageTravel.backTravel(translation: Double(translation), rightToLeft: rightToLeft),
            predictedTravel: SetupPageTravel.backTravel(translation: Double(predicted), rightToLeft: rightToLeft),
            width: Double(width))
    }
}

/// The full-width slide, its direction taken from the flow at the moment of the move.
private struct OnboardingPageSlide: Transition {
    let coordinator: OnboardingCoordinator
    let rightToLeft: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        let direction = coordinator.flow?.direction ?? .forward
        let shift: CGFloat = if phase == .willAppear {
            OnboardingPageMotion.offset(.incoming, direction, rightToLeft: rightToLeft)
        } else if phase == .didDisappear {
            OnboardingPageMotion.offset(.outgoing, direction, rightToLeft: rightToLeft)
        } else {
            0
        }
        content.visualEffect { view, proxy in
            view.offset(x: proxy.size.width * shift)
        }
    }
}
