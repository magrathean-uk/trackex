import SwiftUI

extension TrackexSeriesCanvas {
    // Split per layer rather than written as one closure: a single Canvas draw handling dual
    // y-mappings, bands and degraded data runs straight into SwiftLint's function_body_length and
    // cyclomatic_complexity ceilings, and a new DesignSystem file cannot inherit a baseline.

    func draw(context: inout GraphicsContext, plot: CGRect) {
        drawBands(context: &context, plot: plot)
        drawGrid(context: &context, plot: plot)
        drawSeries(context: &context, plot: plot)
        drawScrub(context: &context, plot: plot)
    }

    func drawBands(context: inout GraphicsContext, plot: CGRect) {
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

    func drawGrid(context: inout GraphicsContext, plot: CGRect) {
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

    func drawAxisLabels(context: inout GraphicsContext, plot: CGRect) {
        let lines = max(model.gridLineCount - 1, 1)
        for (index, text) in model.yLabels.enumerated() where index <= lines {
            let y = plot.maxY - plot.height * CGFloat(index) / CGFloat(lines)
            context.draw(label(text), at: CGPoint(x: plot.minX - 6, y: y), anchor: .trailing)
        }
        drawXLabels(context: &context, plot: plot)
    }

    func label(_ text: String) -> Text {
        Text(verbatim: text).font(TrackexType.axisLabel).foregroundStyle(TrackexInk.text2)
    }

    func drawSeries(context: inout GraphicsContext, plot: CGRect) {
        for series in model.series {
            drawLoneSamples(of: series, context: &context, plot: plot)
            let style = StrokeStyle(lineWidth: series.lineWidth, lineCap: .round, lineJoin: .round, dash: series.dash)
            for (index, original) in series.runs.enumerated() where original.count > 1 {
                // A dense run is drawn from what its width can show (#307); a stepped series needs every sample.
                let columns = RunReduction.columns(plotWidth: plot.width)
                let coloured = series.segmentColours?[safe: index].flatMap { $0.count == original.count - 1 ? $0 : nil }
                let reduced = series.isStepped
                    ? (points: original, tags: coloured)
                    : model.reductions.reduced(series.id, run: index, columns: columns) {
                        RunReduction.reduce(original, tags: coloured, domain: model.xDomain, columns: columns)
                    }
                if let colours = reduced.tags {
                    drawColouredRun(reduced.points, colours: colours, series: series, context: &context, plot: plot)
                } else {
                    context.stroke(
                        buildPath(run: reduced.points, series: series, plot: plot), with: .color(series.role.color), style: style)
                }
            }
        }
    }

    func buildPath(run: [CGPoint], series: Series, plot: CGRect) -> Path {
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

    func drawScrub(context: inout GraphicsContext, plot: CGRect) {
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
    /// A run of one sample has no line to draw; it shows as a dot, so a reading the scrub can still give has a mark.
    func drawLoneSamples(of series: Series, context: inout GraphicsContext, plot: CGRect) {
        let radius = max(series.lineWidth, 2) * 0.75
        for run in series.runs where run.count == 1 {
            guard let point = run.first else { continue }
            let centre = CGPoint(x: x(for: point.x, plot: plot), y: y(for: point.y, axis: series.axis, plot: plot))
            let dot = CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)
            context.fill(Path(ellipseIn: dot), with: .color(series.role.color))
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
