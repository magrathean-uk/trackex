// Source: teslatlas-service (app/Teslatlas/UI/DesignSystem/ColorPalette.swift), AGPL-3.0-only, lifted and made cross-platform.

import SwiftUI

// Semantic colour lives in the package resources (Colors.xcassets) as light/dark
// pairs. Nothing here is a universal literal: a single value used in both
// appearances is what let the donor's `errorRed` fall to 3.06:1 on white.

public extension Color {
    static let drivingBlue = Color("DrivingBlue", bundle: .module)
    static let chargingGreen = Color("ChargingGreen", bundle: .module)
    static let dcChargeRed = Color("DCChargeRed", bundle: .module)
    static let idleGray = Color("IdleGray", bundle: .module)
    static let cautionAmber = Color("CautionAmber", bundle: .module)
    static let errorRed = Color("ErrorRed", bundle: .module)
    static let successGreen = Color("SuccessGreen", bundle: .module)
    static let chartChargingGreen = Color("ChartChargingGreen", bundle: .module)
    static let chartDCChargeRed = Color("ChartDCChargeRed", bundle: .module)

    /// The app accent; the same pair as `drivingBlue`.
    static let trackexAccent = drivingBlue
}

/// The role a series plays in a chart. Charts bind to a role, never to a hue,
/// so the same quantity is the same colour on every screen. Series are also
/// distinguished by labels and mark form rather than hue alone.
public enum TTSeriesRole: CaseIterable, Sendable {
    /// Distance, speed and the reserve that moves it.
    case motion
    /// Energy arriving.
    case energy
    /// Energy leaving fast, or a loss.
    case rate
    /// The baseline a comparison is drawn against.
    case idle

    public var color: Color {
        switch self {
        case .motion: return .drivingBlue
        case .energy: return .chartChargingGreen
        case .rate: return .chartDCChargeRed
        case .idle: return .idleGray
        }
    }
}

// Exclusion is encoded by form, not by a fifth hue: an excluded sample is a
// hollow mark in the series' own hue (`TTChartLegendChip.Symbol.hollow`), which
// stays legible in greyscale.
