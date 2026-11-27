// Source: teslatlas-service (app/Teslatlas/UI/DesignSystem/ColorPalette.swift), AGPL-3.0-only, lifted and made cross-platform.

import SwiftUI

// The Trackex palette (docs/design/DESIGN.md, "Colour tokens"). The app is dark
// only: every colour set in Colors.xcassets holds one value, used for every
// appearance. The hex values live in the colour sets, nowhere else in Swift.

public extension Color {
    // Surfaces and text.
    static let surfaceBase = Color("SurfaceBase", bundle: .module)
    static let surfaceRaised = Color("SurfaceRaised", bundle: .module)
    static let surfaceControl = Color("SurfaceControl", bundle: .module)
    static let mapBackdrop = Color("MapBackdrop", bundle: .module)
    static let textPrimary = Color("TextPrimary", bundle: .module)
    static let textSecondary = Color("TextSecondary", bundle: .module)
    /// Hints, disabled, axis labels; never for essential text.
    static let textTertiary = Color("TextTertiary", bundle: .module)
    /// White at 8 %: separators and the floating-surface border.
    static let hairline = Color("Hairline", bundle: .module)

    // Accent, route and status.
    /// The accent: primary buttons, selected chips, active toggles, zone rings.
    static let trackexAccent = Color("TrackexAccent", bundle: .module)
    /// Text and glyphs on any accent or status fill.
    static let onFill = Color("OnFill", bundle: .module)
    /// The all-time glow colour.
    static let routeGlow = Color("RouteGlow", bundle: .module)
    /// Something waits: unsent points, pending deletion, cached map, notifications off.
    static let statusPending = Color("StatusPending", bundle: .module)
    /// Tracking stopped, quarantined points, re-arm needed, destructive actions.
    static let statusError = Color("StatusError", bundle: .module)
    /// "Nothing waiting to upload from this iPhone" and Health background import on; nowhere else.
    static let statusOK = Color("StatusOK", bundle: .module)

    // Speed bands, walk to fast (`TTRoute.speedStops`, `SpeedBand`).
    static let speedRamp0 = Color("SpeedRamp0", bundle: .module)
    static let speedRamp1 = Color("SpeedRamp1", bundle: .module)
    static let speedRamp2 = Color("SpeedRamp2", bundle: .module)
    static let speedRamp3 = Color("SpeedRamp3", bundle: .module)
    static let speedRamp4 = Color("SpeedRamp4", bundle: .module)
    /// The five band colours indexed by `SpeedBand.rawValue`, the same values as `TTRoute.speedStops`.
    static let speedBandColours: [Color] = [speedRamp0, speedRamp1, speedRamp2, speedRamp3, speedRamp4]
}

/// The role a series plays in a chart. Charts bind to a role, never to a hue,
/// so the same quantity is the same colour on every screen. Series are also
/// distinguished by labels and mark form rather than hue alone.
public enum TTSeriesRole: CaseIterable, Sendable {
    /// Distance and speed.
    case motion
    /// The baseline a comparison is drawn against.
    case idle

    public var color: Color {
        switch self {
        case .motion: return .trackexAccent
        case .idle: return .textTertiary
        }
    }
}

// Exclusion is encoded by form, not by another hue: an excluded sample is a
// hollow mark in the series' own hue (`TTChartLegendChip.Symbol.hollow`), which
// stays legible in greyscale.
