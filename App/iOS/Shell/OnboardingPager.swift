import SwiftUI
import TrackexUI

// The first-run pager's own pieces: the header that stays put and the full-width page slide under it
// (`OnboardingView`).

/// Back and the segmented progress, in the safe top inset. In the flow it is drawn once by `OnboardingView` and
/// stays put while the pages slide; Back changes with the page and the next segment fills.
struct OnboardingHeader: View {
    let progress: OnboardingProgress
    let back: (@MainActor () -> Void)?
    let busy: Bool

    var body: some View {
        HStack(spacing: MagraSpace.m) {
            if let back {
                Button(action: back) {
                    Image(systemName: "chevron.left")
                        .font(MagraType.cardTitle)
                        .foregroundStyle(Color.trackexAccent)
                        .trackexMinimumTapTarget()
                }
                .accessibilityLabel("Back")
                .accessibilityIdentifier("onboarding.back")
                .disabled(busy)
            }
            OnboardingProgressBar(progress: progress)
        }
        .padding(.horizontal, MagraSpace.xl)
        .frame(minHeight: MagraLayout.minimumTapTarget + MagraSpace.xs)
        .background(Color.surfaceBase)
    }
}

/// How first run moves between pages (docs/design/DESIGN.md, "First run"): the whole page slides a full width,
/// the next one in from the trailing edge while the last one leaves by the leading edge, and the other way on
/// Back, under a header that stays put. Reduce Motion cross-fades. Pure parts are static so a test can pin them.
enum OnboardingPageMotion {
    enum Role: Sendable, Equatable { case incoming, outgoing }

    /// The page's offset in page widths at the start (incoming) or end (outgoing) of a move.
    static func offset(_ role: Role, _ direction: OnboardingFlowState.Direction) -> CGFloat {
        switch (role, direction) {
        case (.incoming, .forward), (.outgoing, .back): 1
        case (.incoming, .back), (.outgoing, .forward): -1
        }
    }

    /// The page transition. The direction is read from the coordinator when the move starts, not when the
    /// outgoing page was last drawn, so a Back after a forward move leaves by the trailing edge.
    @MainActor static func transition(reduceMotion: Bool, coordinator: OnboardingCoordinator) -> AnyTransition {
        reduceMotion ? .opacity : AnyTransition(OnboardingPageSlide(coordinator: coordinator))
    }

    @MainActor static func animation(reduceMotion: Bool) -> Animation? {
        TrackexMotion.pageSlide(reduceMotion: reduceMotion)
    }

    /// The edge swipe goes Back once dragged, or flung, past this share of the page width.
    static let swipeThreshold: CGFloat = 0.35

    /// Whether a released edge swipe goes Back: dragged past the threshold, or flung so it would end past half.
    static func swipeCompletes(translation: CGFloat, predicted: CGFloat, width: CGFloat) -> Bool {
        guard width > 0, translation > 0 else { return false }
        return translation > width * swipeThreshold || predicted > width / 2
    }
}

/// The full-width slide, its direction taken from the flow at the moment of the move.
private struct OnboardingPageSlide: Transition {
    let coordinator: OnboardingCoordinator

    func body(content: Content, phase: TransitionPhase) -> some View {
        let direction = coordinator.flow?.direction ?? .forward
        let shift: CGFloat = if phase == .willAppear {
            OnboardingPageMotion.offset(.incoming, direction)
        } else if phase == .didDisappear {
            OnboardingPageMotion.offset(.outgoing, direction)
        } else {
            0
        }
        content.visualEffect { view, proxy in
            view.offset(x: proxy.size.width * shift)
        }
    }
}
