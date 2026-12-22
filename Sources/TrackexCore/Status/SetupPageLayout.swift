import Foundation

// How a first-run page uses a short screen, and which way its pages travel (#289). Pure, so the thresholds and
// the reading-direction rules are tested without a view or a device.

/// How much of the decorative hero a page keeps. The title, the reason and the actions are never reduced:
/// decoration gives way first.
public enum SetupHeroSize: Equatable, Sendable {
    case full, reduced, hidden

    /// Heights are the scroll area's own (the screen less the bars), in points. Below `reducedBelow` the hero
    /// shrinks; below `hiddenBelow` it goes. A page whose hero is its brand (Welcome) always keeps it.
    public static let reducedBelow = 640.0
    public static let hiddenBelow = 480.0

    public static func size(availableHeight: Double, keepsHero: Bool) -> SetupHeroSize {
        guard !keepsHero, availableHeight > 0 else { return .full }
        if availableHeight < hiddenBelow { return .hidden }
        return availableHeight < reducedBelow ? .reduced : .full
    }
}

/// Page travel and the edge swipe, resolved from the leading edge: Back goes towards the leading edge's side,
/// which is the left in a left-to-right language and the right in a right-to-left one.
public enum SetupPageTravel {
    public enum Role: Sendable, Equatable { case incoming, outgoing }

    /// The page's horizontal offset in page widths, positive to the right, at the start (incoming) or end
    /// (outgoing) of a move. Forward comes in from the trailing edge and leaves by the leading edge.
    public static func offset(_ role: Role, forward: Bool, rightToLeft: Bool) -> Double {
        let towardsTrailing: Double = switch (role, forward) {
        case (.incoming, true), (.outgoing, false): 1
        case (.incoming, false), (.outgoing, true): -1
        }
        return rightToLeft ? -towardsTrailing : towardsTrailing
    }

    /// A drag's horizontal translation (positive to the right) as travel away from the leading edge: positive
    /// is the direction of Back.
    public static func backTravel(translation: Double, rightToLeft: Bool) -> Double {
        rightToLeft ? -translation : translation
    }

    /// The share of the page width the edge swipe must pass to go Back.
    public static let threshold = 0.35

    /// Whether a released edge swipe goes Back: dragged past the threshold, or flung so it would end past half.
    /// Both values are travel in the direction of Back, so a drag the other way, or one that was cancelled and
    /// reset to nothing, never completes.
    public static func completes(travel: Double, predictedTravel: Double, width: Double) -> Bool {
        guard width > 0, travel > 0 else { return false }
        return travel > width * threshold || predictedTravel > width / 2
    }

    /// How far the page follows the finger, in screen points (positive to the right).
    public static func pageOffset(translation: Double, rightToLeft: Bool) -> Double {
        let travel = max(0, backTravel(translation: translation, rightToLeft: rightToLeft))
        return rightToLeft ? -travel : travel
    }
}
