// Source: teslatlas-service (app/Teslatlas/UI/DesignSystem/TTChart.swift), AGPL-3.0-only, lifted and made cross-platform.

import SwiftUI

/// Chart primitives.
///
/// This file lives under `DesignSystem/` because that is the one tree
/// `scripts/lint-design.sh` exempts from the hard-coded colour and font ban.
/// Everything outside this tree binds to the tokens below rather than restating them.
///
/// Deliberately **no radius token**: bar marks clip with `MagraRadius.chartBar`.
public enum TrackexChart {
    /// One gridline.
    ///
    /// Two reconciliations, both deliberate. Weight: the tree carried 1.0/dash[5,5] on two charts
    /// and 0.7/dash[4,5] on a third. The finer weight wins — it sits in `Color.hairline`'s 0.5pt
    /// register and keeps the grid subordinate to the data. Alpha: 0.18 (a named rung) beats a raw
    /// 0.20, costing one imperceptible 0.02 step on one chart.
    ///
    /// Do **not** drop the grid to `TrackexOpacity.light`: `.secondary` already carries roughly 0.6
    /// system alpha, so 0.12 resolves to ~0.07 effective and the grid disappears against the dark
    /// end of the background.
    public static let gridStroke = StrokeStyle(lineWidth: 0.7, dash: [4, 5])

    public static var gridColor: Color { TrackexInk.grid }

    /// A background band annotating a plot region — heater segments, confidence intervals.
    ///
    /// Bands are washes, not data. This is the one place a hue is legally drawn below full alpha;
    /// a *mark* in the same hue must stay opaque.
    ///
    /// Takes a `Color` rather than a `TrackexSeriesRole` because every band in the app so far is a
    /// caveat *about* the data rather than a series *in* it — the heater segments on the charge
    /// curve are amber for that reason. A role-typed overload existed and had no call site; if a
    /// band ever needs to echo a specific series, reintroduce it then rather than carrying it
    /// unused. `TrackexChart.bandFill(.cautionAmber)` resolves here.
    public static func bandFill(_ color: Color) -> Color {
        color.opacity(MagraOpacity.tint)
    }

    /// The reference rule behind a trend — the 100% line, the target, the prior-period baseline.
    /// An annotation, not a series: heavier than the grid, lighter than any data mark.
    public static var referenceRuleColor: Color { .secondary.opacity(TrackexOpacity.reference) }
}
