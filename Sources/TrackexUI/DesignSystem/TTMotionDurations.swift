// Source: teslatlas-service (app/Teslatlas/UI/DesignSystem/TTMotionDurations.swift), AGPL-3.0-only, lifted and made cross-platform.

import Foundation

/// The complete motion ladder. Three rungs.
///
/// Adding a fourth means deleting one, in the same commit, with every call site
/// migrated. Three is the smallest set where each rung is a different *class of
/// event* rather than a different number — 0.22 and 0.25 are not perceptually
/// distinguishable, so shipping both is sprawl, not nuance.
///
/// The three rung values are asserted in `DesignSystemTests`. This type stays
/// Foundation-only so it carries no SwiftUI dependency.
public enum TTMotionDuration {
    /// ACKNOWLEDGE — a control registered a touch, a loading phase advanced, a
    /// progress fill moved, a scroll ran to a target.
    ///
    /// Apple reference (measured on iOS 27): `.interactiveSpring` response 0.15
    /// is the fastest thing the platform ships and exists for gesture tracking;
    /// `CATransaction.animationDuration()` is 0.25. 0.20 sits between them.
    /// The previous 0.12 was below everything Apple ships — it was inherited
    /// from the Reduce Motion fade and should never have become a general rung.
    public static let acknowledge: Double = 0.20

    /// SWAP — one structural slot replaced its contents, or a cover left.
    ///
    /// Apple reference: unparameterised `.easeIn/.easeOut/.easeInOut/.linear`
    /// all default to 0.35s. 0.30 is deliberately just inside that for a
    /// crossfade, which needs less time than a moving transition.
    public static let swap: Double = 0.30

    /// VALUE — an already-present element moved to a new reading.
    ///
    /// Apple reference: the designed springs (`.smooth`/`.snappy`/`.bouncy`)
    /// all default to a 0.5s *perceptual* duration. 0.35 is a deliberate
    /// tightening for numeric rolls, which read as sluggish at 0.5.
    public static let value: Double = 0.35
}

/// A hold, not an animation. Deliberately a different type so it can never be
/// passed where a curve duration is expected.
public enum TTDwell {
    /// Lets the user register a completed state before the screen changes.
    /// The only sanctioned deliberate delay in the app.
    public static let confirmation: Duration = .milliseconds(300)
}
