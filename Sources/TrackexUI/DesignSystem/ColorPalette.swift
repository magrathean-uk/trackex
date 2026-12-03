// Source: teslatlas-service (app/Teslatlas/UI/DesignSystem/ColorPalette.swift), AGPL-3.0-only, lifted and made cross-platform.

import SwiftUI

// The Trackex palette (docs/design/DESIGN.md, "Colour tokens"). Colour sets
// resolve the appearance for native chrome. The dark map and its route palette
// keep fixed colours. Component values live in Colors.xcassets.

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
    /// Appearance-aware separator and floating-surface border at 8%.
    static let hairline = Color("Hairline", bundle: .module)

    // Accent, route and status.
    /// The accent: primary buttons, selected chips, active toggles, zone rings.
    static let trackexAccent = Color("TrackexAccent", bundle: .module)
    /// Ink for a text action on a neutral surface.
    static let trackexActionInk = Color("TrackexActionInk", bundle: .module)
    /// Text and glyphs on the amber primary fill.
    static let onFill = Color("OnFill", bundle: .module)
    /// Text and glyphs on a filled error action.
    static let onErrorFill = Color("OnErrorFill", bundle: .module)
    /// The all-time glow colour.
    static let routeGlow = Color("RouteGlow", bundle: .module)
    /// Something waits: unsent points, pending deletion, cached map, notifications off.
    static let statusPending = Color("StatusPending", bundle: .module)
    /// Tracking stopped, quarantined points, re-arm needed, destructive actions.
    static let statusError = Color("StatusError", bundle: .module)
    /// "Nothing waiting to upload from this iPhone" and Health background import on; nowhere else.
    static let statusOK = Color("StatusOK", bundle: .module)

    // Speed bands, walk to fast (`TrackexRoute.speedStops`, `SpeedBand`).
    static let speedRamp0 = Color("SpeedRamp0", bundle: .module)
    static let speedRamp1 = Color("SpeedRamp1", bundle: .module)
    static let speedRamp2 = Color("SpeedRamp2", bundle: .module)
    static let speedRamp3 = Color("SpeedRamp3", bundle: .module)
    static let speedRamp4 = Color("SpeedRamp4", bundle: .module)
    /// The five band colours indexed by `SpeedBand.rawValue`, the same values as `TrackexRoute.speedStops`.
    static let speedBandColours: [Color] = [speedRamp0, speedRamp1, speedRamp2, speedRamp3, speedRamp4]
}

/// The role a series plays in a chart. Charts bind to a role, never to a hue,
/// so the same quantity is the same colour on every screen. Series are also
/// distinguished by labels and mark form rather than hue alone.
public enum TrackexSeriesRole: CaseIterable, Sendable {
    /// Distance and speed. Marks only (lines, swatches); text beside a series reads in `MagraColor.text2`.
    case motion
    /// The baseline a comparison is drawn against.
    case idle

    public var color: Color {
        switch self {
        case .motion: return Self.motionColor
        case .idle: return .textTertiary
        }
    }

    #if os(watchOS)
    static let motionColor = Color.trackexAccent
    #else
    /// The product accent pair from magra.config.json (#AA5A00 light, #FFA845 dark; `MagraAdoptionTests` keeps
    /// them equal). The TrackexAccent asset is #FFA845 in both appearances, about 2:1 on a white card, under the
    /// 3:1 a chart mark needs in light.
    /// magra-allow: raw-value mirrors magra.config.json, see MagraAdoptionTests
    public static let motionAccent = MagraAccent.custom(light: 0xAA5A00, dark: 0xFFA845)
    static let motionColor = motionAccent.color
    #endif
}

// Exclusion is encoded by form, not by another hue: an excluded sample is a
// hollow mark in the series' own hue (`TrackexChartLegendChip.Symbol.hollow`), which
// stays legible in greyscale.
