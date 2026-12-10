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

    /// Everything the body needs, computed once off-main.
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
    }

    public let model: Model
    public var height: CGFloat = 200
    /// Scrub position in x-domain units. Direct manipulation, the value follows the finger with
    /// no animation, because an animated scrub lags the gesture and reads as sluggishness.
    @Binding public var scrubX: Double?
    /// Room under the plot for the x labels; it follows the label font's size, so large text is not cut.
    @ScaledMetric(relativeTo: .caption2) private var bottomInset: CGFloat = Self.baseBottomInset
    @ScaledMetric(relativeTo: .caption2) private var leftInset: CGFloat = Self.baseLeftInset

    public init(model: Model, height: CGFloat = 200, scrubX: Binding<Double?> = .constant(nil)) {
        self.model = model
        self.height = height
        self._scrubX = scrubX
    }

    public var body: some View {
        GeometryReader { proxy in
            let plot = CGRect(
                x: leftInset,
                y: Self.topInset,
                width: max(1, proxy.size.width - leftInset - Self.rightInset),
                height: max(1, proxy.size.height - Self.topInset - bottomInset)
            )
            Canvas { context, _ in
                draw(context: &context, plot: plot)
            }
            .contentShape(Rectangle())
            .gesture(scrubGesture(plot: plot))
        }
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

    private static let baseLeftInset: CGFloat = 44
    private static let rightInset: CGFloat = 40
    private static let topInset: CGFloat = 10
    private static let baseBottomInset: CGFloat = 22

    // MARK: - Draw, decomposed
    //
    // Split per layer rather than written as one closure: a single Canvas draw handling dual
    // y-mappings, bands and degraded data runs straight into SwiftLint's function_body_length and
    // cyclomatic_complexity ceilings, and a new DesignSystem file cannot inherit a baseline.

    private func draw(context: inout GraphicsContext, plot: CGRect) {
        drawBands(context: &context, plot: plot)
        drawGrid(context: &context, plot: plot)
        drawSeries(context: &context, plot: plot)
        drawScrub(context: &context, plot: plot)
    }

    private func drawBands(context: inout GraphicsContext, plot: CGRect) {
        for band in model.bands {
            let startX = x(for: band.startX, plot: plot)
            let endX = x(for: band.endX, plot: plot)
            let rect = CGRect(
                x: startX,
                y: plot.minY,
                width: max(1, endX - startX),
                height: plot.height
            )
            context.fill(Path(rect), with: .color(band.color))
        }
    }

    private func drawGrid(context: inout GraphicsContext, plot: CGRect) {
        guard model.gridLineCount > 1 else { return }
        var path = Path()
        for step in 0 ..< model.gridLineCount {
            let fraction = CGFloat(step) / CGFloat(model.gridLineCount - 1)
            let y = plot.maxY - plot.height * fraction
            path.move(to: CGPoint(x: plot.minX, y: y))
            path.addLine(to: CGPoint(x: plot.maxX, y: y))
        }
        context.stroke(path, with: .color(TrackexChart.gridColor), style: TrackexChart.gridStroke)
        drawAxisLabels(context: &context, plot: plot)
    }

    private func drawAxisLabels(context: inout GraphicsContext, plot: CGRect) {
        let lines = max(model.gridLineCount - 1, 1)
        for (index, text) in model.yLabels.enumerated() where index <= lines {
            let y = plot.maxY - plot.height * CGFloat(index) / CGFloat(lines)
            context.draw(label(text), at: CGPoint(x: plot.minX - 6, y: y), anchor: .trailing)
        }
        drawXLabels(context: &context, plot: plot)
    }

    private func label(_ text: String) -> Text {
        Text(verbatim: text).font(TrackexType.axisLabel).foregroundStyle(TrackexInk.text2)
    }

    private func drawSeries(context: inout GraphicsContext, plot: CGRect) {
        for series in model.series {
            let style = StrokeStyle(lineWidth: series.lineWidth, lineCap: .round, lineJoin: .round, dash: series.dash)
            for (index, run) in series.runs.enumerated() where run.count > 1 {
                if let colours = series.segmentColours?[safe: index], colours.count == run.count - 1 {
                    drawColouredRun(run, colours: colours, series: series, context: &context, plot: plot)
                } else {
                    context.stroke(buildPath(run: run, series: series, plot: plot), with: .color(series.role.color), style: style)
                }
            }
        }
    }

    private func buildPath(run: [CGPoint], series: Series, plot: CGRect) -> Path {
        var path = Path()
        var previous: CGPoint?
        for (index, point) in run.enumerated() {
            let mapped = CGPoint(
                x: x(for: Double(point.x), plot: plot),
                y: y(for: Double(point.y), axis: series.axis, plot: plot)
            )
            if index == 0 {
                path.move(to: mapped)
            } else if series.isStepped, let previous {
                path.addLine(to: CGPoint(x: mapped.x, y: previous.y))
                path.addLine(to: mapped)
            } else {
                path.addLine(to: mapped)
            }
            previous = mapped
        }
        return path
    }

    private func drawScrub(context: inout GraphicsContext, plot: CGRect) {
        guard let scrubX else { return }
        let position = x(for: scrubX, plot: plot)
        var path = Path()
        path.move(to: CGPoint(x: position, y: plot.minY))
        path.addLine(to: CGPoint(x: position, y: plot.maxY))
        context.stroke(
            path,
            with: .color(TrackexChart.referenceRuleColor),
            style: StrokeStyle(lineWidth: 1)
        )
    }

    // MARK: - Scale

    private func x(for value: Double, plot: CGRect) -> CGFloat {
        let span = model.xDomain.upperBound - model.xDomain.lowerBound
        guard span > 0 else { return plot.minX }
        let fraction = (value - model.xDomain.lowerBound) / span
        return plot.minX + plot.width * CGFloat(min(max(fraction, 0), 1))
    }

    private func y(for value: Double, axis: Axis, plot: CGRect) -> CGFloat {
        let domain = axis == .primary ? model.primaryDomain : model.secondaryDomain
        let span = domain.upperBound - domain.lowerBound
        guard span > 0 else { return plot.maxY }
        let fraction = (value - domain.lowerBound) / span
        return plot.maxY - plot.height * CGFloat(min(max(fraction, 0), 1))
    }

    private func scrubGesture(plot: CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard plot.width > 0 else { return }
                let fraction = min(max((value.location.x - plot.minX) / plot.width, 0), 1)
                let span = model.xDomain.upperBound - model.xDomain.lowerBound
                scrubX = model.xDomain.lowerBound + Double(fraction) * span
            }
            .onEnded { _ in
                scrubX = nil
            }
    }
}

extension TrackexSeriesCanvas {
    /// One stroke per stretch of equal colour, so a run of one band is still one path.
    func drawColouredRun(
        _ run: [CGPoint], colours: [Color], series: Series, context: inout GraphicsContext, plot: CGRect
    ) {
        let style = StrokeStyle(lineWidth: series.lineWidth, lineCap: .round, lineJoin: .round, dash: series.dash)
        var start = 0
        while start < colours.count {
            var end = start
            while end + 1 < colours.count, colours[end + 1] == colours[start] { end += 1 }
            let stretch = Array(run[start...(end + 1)])
            context.stroke(buildPath(run: stretch, series: series, plot: plot), with: .color(colours[start]), style: style)
            start = end + 1
        }
    }
}

extension TrackexSeriesCanvas {
    /// One x label ready to draw: its text, the x it hangs from and how it hangs there.
    struct PlacedLabel {
        let text: GraphicsContext.ResolvedText
        let x: CGFloat
        let anchor: UnitPoint

        /// The horizontal extent the label covers.
        var span: ClosedRange<CGFloat> {
            let width = text.measure(in: CGSize(width: CGFloat.infinity, height: .infinity)).width
            let start = x - width * anchor.x
            return start...(start + width)
        }
    }

    /// The labels under the plot. The first and last hang inside the plot's edges, so the first never meets
    /// the y label '0' at the corner and the last is not cut off by the canvas. At large text sizes the clock
    /// labels are wider than their spacing: those that would collide are left out.
    func drawXLabels(context: inout GraphicsContext, plot: CGRect) {
        let placed = model.xLabels.map { item in
            let anchor: UnitPoint =
                item.position <= model.xDomain.lowerBound ? .topLeading
                : item.position >= model.xDomain.upperBound ? .topTrailing : .top
            return PlacedLabel(text: context.resolve(label(item.text)), x: x(for: item.position, plot: plot), anchor: anchor)
        }
        for index in Self.keptLabels(placed.map(\.span), gap: Self.xLabelGap) {
            let item = placed[index]
            context.draw(item.text, at: CGPoint(x: item.x, y: plot.maxY + 4), anchor: item.anchor)
        }
    }

    /// The least room between two x labels.
    static let xLabelGap: CGFloat = 8

    /// Which x labels to draw, given each one's horizontal extent in order: the first always, the last when it
    /// clears the first, and each one between when it clears the label kept before it and the last.
    nonisolated static func keptLabels(_ spans: [ClosedRange<CGFloat>], gap: CGFloat) -> [Int] {
        guard let first = spans.indices.first else { return [] }
        func clear(_ left: ClosedRange<CGFloat>, _ right: ClosedRange<CGFloat>) -> Bool {
            left.upperBound + gap <= right.lowerBound
        }
        let last = spans.indices.last.flatMap { $0 != first && clear(spans[first], spans[$0]) ? $0 : nil }
        var kept = [first]
        for index in spans.indices.dropFirst().dropLast() {
            guard let previous = kept.last, clear(spans[previous], spans[index]) else { continue }
            if let last, !clear(spans[index], spans[last]) { continue }
            kept.append(index)
        }
        if let last { kept.append(last) }
        return kept
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
