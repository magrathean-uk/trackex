// Source: teslatlas-service (app/Teslatlas/UI/DesignSystem/TTMotion.swift), AGPL-3.0-only, lifted and made cross-platform.

import SwiftUI

/// Motion has one job in Trackex: absorb a change so the eye stays continuous
/// across it. It never introduces content, never announces a screen, and never
/// decorates a container.
///
/// Every duration here resolves to `MagraDuration` (the kit ladder). Feature code may not
/// construct an `Animation` — it calls one of these accessors. Reduce Motion
/// resolves every state change to the same short opacity-safe fade.
public enum TrackexMotion {
    // Existing constant names, re-pointed onto the ladder. Names are kept because
    // call sites reference them; only the values collapse.
    /// Deliberately shorter than any ladder rung: this is the minimal fade
    /// substituted for users who asked for less motion, not a "fast" option.
    public static let reduceMotionFadeDuration: Double = MagraDuration.reducedFade
    public static let loadingStepDuration: Double = MagraDuration.acknowledge
    public static let contentSwapDuration: Double = MagraDuration.swap
    public static let flyoverEntryDuration: Double = MagraDuration.swap
    public static let valueChangeDuration: Double = MagraDuration.value

    // The curve constants. These are the only bare `Animation` values in
    // the app; feature code routes through the policy methods below.
    //
    // Note `valueCurve` is `.snappy`, which is a SPRING — measured on iOS 27 it
    // resolves to FluidSpringAnimation(response:, dampingFraction: 0.85), i.e.
    // Apple's designed bounce of 0.15. That is intentional. The system's rule is
    // "no perceptible overshoot", NOT "no springs" — a blanket anti-spring rule
    // would be contradicted by this very line, and by Apple's own guidance that
    // springs are the right default for UI motion.
    public static let acknowledgeCurve = Animation.easeOut(duration: MagraDuration.acknowledge)
    public static let swapCurve = Animation.easeOut(duration: MagraDuration.swap)
    public static let valueCurve = Animation.snappy(duration: MagraDuration.value)
    /// A page slide: Apple's `.smooth` spring (no overshoot) at the VALUE rung, close to the system push.
    public static let pageCurve = Animation.smooth(duration: MagraDuration.value)

    public static var fade: Animation {
        .easeOut(duration: reduceMotionFadeDuration)
    }

    /// The app-wide Reduce Motion contract is one 0.12-second opacity-safe
    /// fade for state changes. It avoids moving/continuous effects while
    /// preventing abrupt visual substitutions.
    public static func animation(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? fade : animation
    }

    /// Kept as the semantic spelling for opacity-only callers.
    public static func fadeSafeAnimation(_ animation: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? fade : animation
    }

    /// A control registered a touch, or a loading phase advanced.
    public static func acknowledge(reduceMotion: Bool) -> Animation? {
        animation(acknowledgeCurve, reduceMotion: reduceMotion)
    }

    public static func flyoverEntry(reduceMotion: Bool) -> Animation? {
        fadeSafeAnimation(swapCurve, reduceMotion: reduceMotion)
    }

    public static func loadingStep(reduceMotion: Bool) -> Animation? {
        animation(acknowledgeCurve, reduceMotion: reduceMotion)
    }

    /// Crossfade between a loading placeholder and its resolved content.
    /// Opacity-only, so Reduce Motion keeps a shortened fade rather than snapping.
    public static func contentSwap(reduceMotion: Bool) -> Animation? {
        fadeSafeAnimation(swapCurve, reduceMotion: reduceMotion)
    }

    /// One full screen of a paged flow (first run) sliding in while the last one slides out, or the release of
    /// an interactive back swipe. Reduce Motion gets the short fade, and the caller swaps the slide for a
    /// cross-fade.
    public static func pageSlide(reduceMotion: Bool) -> Animation? {
        animation(pageCurve, reduceMotion: reduceMotion)
    }

    /// Numeric/text value changes use the same Reduce Motion fade contract.
    public static func valueChange(reduceMotion: Bool) -> Animation? {
        animation(valueCurve, reduceMotion: reduceMotion)
    }

    /// Continuous replay is movement, not a state transition. It is disabled
    /// under Reduce Motion; users can still inspect a flyover by scrubbing its
    /// timeline without an autonomous camera or vehicle animation.
    public static func allowsContinuousFlyoverPlayback(reduceMotion: Bool) -> Bool {
        !reduceMotion
    }
}
