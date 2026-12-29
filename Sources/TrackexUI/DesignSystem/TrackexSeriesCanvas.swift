// Source: teslatlas-service (app/Teslatlas/UI/DesignSystem/TTSeriesCanvas.swift), AGPL-3.0-only, lifted and made cross-platform.

import SwiftUI

/// Draws sampled series on a canvas. The caller supplies contiguous runs in data coordinates.
public struct TrackexSeriesCanvas: View {
    /// One series, already reduced to plottable points.
    public struct Series: Identifiable, Sendable {
        /// A contiguous run. Optional source data becomes several runs, never one path through
        /// the holes, a line drawn across missing data presents a guess as a measurement.
        public let runs: [[CGPoint]]
        public let role: TrackexSeriesRole
        public let axis: Axis
        public let lineWidth: CGFloat
        public let dash: [CGFloat]
        /// Draw as a step function rather than interpolating between samples. Required where the
        /// source step-holds its last known value, interpolating a staircase invents readings.
        public let isStepped: Bool
        /// One colour per line segment of each run (`runs[r].count - 1` entries), for a line coloured by what it
        /// measures, such as the speed bands; nil draws the whole series in its role's colour.
        public let segmentColours: [[Color]]?
        public let id: String

        public init(
            id: String,
            runs: [[CGPoint]],
            role: TrackexSeriesRole,
            axis: Axis = .primary,
            lineWidth: CGFloat = 2,
            dash: [CGFloat] = [],
            isStepped: Bool = false,
            segmentColours: [[Color]]? = nil
        ) {
            self.id = id
            self.segmentColours = segmentColours
            self.runs = runs
            self.role = role
            self.axis = axis
            self.lineWidth = lineWidth
            self.dash = dash
            self.isStepped = isStepped
        }
    }

    public enum Axis: Sendable {
        case primary
        case secondary
    }

    /// A band drawn behind the grid, annotating a region of x.
    public struct Band: Identifiable, Sendable {
        public let id: String
        public let startX: Double
        public let endX: Double
        public let color: Color
    }

    /// A label under the plot at an x-domain position.
    public struct AxisLabel: Sendable, Hashable {
        public let position: Double
        public let text: String

        public init(position: Double, text: String) {
            self.position = position
            self.text = text
        }
    }

    /// Everything the body needs, prepared by the caller before the view draws. Day builds it in `DayModel`
    /// on the main actor today; the view itself does only the per-width reduction of each run (`reductions`).
    public struct Model: Sendable {
        public let series: [Series]
        public let bands: [Band]
        public let xDomain: ClosedRange<Double>
        public let primaryDomain: ClosedRange<Double>
        public let secondaryDomain: ClosedRange<Double>
        public let gridLineCount: Int
        public let accessibilitySummary: String
        /// Left-axis labels, bottom grid line first; fewer than the grid lines labels only the lowest ones.
        public let yLabels: [String]
        /// Labels under the plot.
        public let xLabels: [AxisLabel]
        /// Words for a scrub position in x-domain units (time and value); nil when nothing is near it.
        public let readout: (@Sendable (Double) -> String?)?
        /// The reduced dense runs (#307), made once per width and kept for this model only: a new model (another day,
        /// rules or units) starts empty, so a superseded reduction is never drawn and is released with its model.
        let reductions = ReducedRunCache()

        public init(
            series: [Series],
            bands: [Band] = [],
            xDomain: ClosedRange<Double>,
            primaryDomain: ClosedRange<Double>,
            secondaryDomain: ClosedRange<Double>? = nil,
            gridLineCount: Int = 5,
            accessibilitySummary: String,
            yLabels: [String] = [],
            xLabels: [AxisLabel] = [],
            readout: (@Sendable (Double) -> String?)? = nil
        ) {
            self.series = series
            self.bands = bands
            self.xDomain = xDomain
            self.primaryDomain = primaryDomain
            self.secondaryDomain = secondaryDomain ?? primaryDomain
            self.gridLineCount = gridLineCount
            self.accessibilitySummary = accessibilitySummary
            self.yLabels = yLabels
            self.xLabels = xLabels
            self.readout = readout
        }

        public var isEmpty: Bool {
            series.allSatisfy { $0.runs.isEmpty }
        }

        /// True when a series is on the secondary axis, the only case that needs a right-hand gutter (#305).
        public var hasSecondaryAxis: Bool {
            series.contains { $0.axis == .secondary }
        }
    }

    public let model: Model
    public var height: CGFloat = 200
    /// Scrub position in x-domain units. Direct manipulation, the value follows the finger with
    /// no animation, because an animated scrub lags the gesture and reads as sluggishness.
    @Binding public var scrubX: Double?
    /// Room under the plot for the x labels; it follows the label font's size, so large text is not cut.
    @ScaledMetric(relativeTo: .caption2) private var bottomInset: CGFloat = Self.baseBottomInset
    /// The widest y label as drawn, measured at the current text size; nil until measured.
    @State private var measuredLabelWidth: CGFloat?
    /// What the drag in progress means, decided once it has travelled far enough to tell.
    @State private var dragIntent = ChartDragIntent.undecided

    public init(model: Model, height: CGFloat = 200, scrubX: Binding<Double?> = .constant(nil)) {
        self.model = model
        self.height = height
        self._scrubX = scrubX
    }

    public var body: some View {
        GeometryReader { proxy in
            let insets = chartInsets
            let plot = CGRect(
                x: insets.left,
                y: Self.topInset,
                width: insets.plotWidth(in: proxy.size.width),
                height: max(1, proxy.size.height - Self.topInset - bottomInset)
            )
            Canvas { context, _ in
                draw(context: &context, plot: plot)
            }
            .contentShape(Rectangle())
            // Alongside the list's own scroll, not over it: only a deliberately sideways drag scrubs (#305).
            .simultaneousGesture(scrubGesture(plot: plot))
        }
        .background(alignment: .topLeading) { labelMeasure }
        // The extra room the larger labels need comes on top of the requested height.
        .frame(height: height + max(0, bottomInset - Self.baseBottomInset))
        // The canvas is opaque to VoiceOver; everything reaches it through the summary.
        .accessibilityHidden(true)
        .overlay {
            Color.clear
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(String(localized: "Chart", bundle: .module)))
                .accessibilityValue(Text(model.accessibilitySummary))
        }
    }

    /// Until the labels are measured, room for three digits at the label font.
    private static let estimatedLabelWidth: CGFloat = 24
    private static let topInset: CGFloat = 10
    private static let baseBottomInset: CGFloat = 22

    private var chartInsets: ChartInsets {
        ChartInsets.make(yLabelWidth: measuredLabelWidth ?? Self.estimatedLabelWidth, hasSecondaryAxis: model.hasSecondaryAxis)
    }

    /// The y labels laid out unseen, for their true width at the current text size and language.
    private var labelMeasure: some View {
        VStack(alignment: .trailing, spacing: 0) {
            ForEach(Array(model.yLabels.enumerated()), id: \.offset) { _, text in
                Text(verbatim: text).font(TrackexType.axisLabel).fixedSize()
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { measuredLabelWidth = $0 }
        .hidden()
        .accessibilityHidden(true)
    }

    // MARK: - Scale

    func x(for value: Double, plot: CGRect) -> CGFloat {
        let span = model.xDomain.upperBound - model.xDomain.lowerBound
        guard span > 0 else { return plot.minX }
        let fraction = (value - model.xDomain.lowerBound) / span
        return plot.minX + plot.width * CGFloat(min(max(fraction, 0), 1))
    }

    func y(for value: Double, axis: Axis, plot: CGRect) -> CGFloat {
        let domain = axis == .primary ? model.primaryDomain : model.secondaryDomain
        let span = domain.upperBound - domain.lowerBound
        guard span > 0 else { return plot.maxY }
        let fraction = (value - domain.lowerBound) / span
        return plot.maxY - plot.height * CGFloat(min(max(fraction, 0), 1))
    }

    /// Scrubs once the drag has gone clearly sideways; a drag that goes up or down is left to the sheet's list.
    private func scrubGesture(plot: CGRect) -> some Gesture {
        DragGesture(minimumDistance: ChartDragIntent.slop / 2)
            .onChanged { value in
                if dragIntent == .undecided { dragIntent = .resolve(value.translation) }
                guard dragIntent == .scrub, plot.width > 0 else { return }
                let fraction = min(max((value.location.x - plot.minX) / plot.width, 0), 1)
                let span = model.xDomain.upperBound - model.xDomain.lowerBound
                scrubX = model.xDomain.lowerBound + Double(fraction) * span
            }
            .onEnded { _ in
                dragIntent = .undecided
                scrubX = nil
            }
    }
}
