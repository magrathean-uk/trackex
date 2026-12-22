import CoreGraphics
import Foundation

/// The room `TrackexSeriesCanvas` leaves around its plot (#305). The left follows the measured y labels, and the
/// right is only the gutter a second axis needs: a single-axis plot keeps its width for the data, because the
/// last clock label hangs inward from the plot's edge and needs no gutter of its own.
struct ChartInsets: Equatable, Sendable {
    var left: CGFloat
    var right: CGFloat

    /// Between the y labels and the plot.
    static let labelGap: CGFloat = 6
    /// Beside the labels, so a glyph's edge is never at the canvas edge.
    static let edgeMargin: CGFloat = 2
    /// Where a right-hand axis's labels would sit.
    static let secondaryGutter: CGFloat = 40
    /// A single-axis plot keeps just enough for the line cap and the last point's dot.
    static let singleAxisGutter: CGFloat = 8
    static let minimumLeft: CGFloat = 16

    static func make(yLabelWidth: CGFloat, hasSecondaryAxis: Bool) -> ChartInsets {
        ChartInsets(
            left: max(minimumLeft, max(0, yLabelWidth) + labelGap + edgeMargin),
            right: hasSecondaryAxis ? secondaryGutter : singleAxisGutter)
    }

    func plotWidth(in canvasWidth: CGFloat) -> CGFloat { max(1, canvasWidth - left - right) }
}

/// What a drag that began on the chart means (#305): sideways it follows the series, up or down it belongs to the
/// sheet's list, which scrolls under it.
enum ChartDragIntent: Equatable, Sendable {
    case undecided, scrub, scroll

    /// Travel before the direction is chosen.
    static let slop: CGFloat = 8
    /// How much further sideways than up or down a drag goes to count as deliberately horizontal.
    static let horizontalBias: CGFloat = 1.5

    static func resolve(_ translation: CGSize) -> ChartDragIntent {
        let across = abs(translation.width), along = abs(translation.height)
        guard max(across, along) >= slop else { return .undecided }
        return across >= along * horizontalBias ? .scrub : .scroll
    }
}
