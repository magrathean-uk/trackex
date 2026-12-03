// magra-v1 app leg: trend chart (Swift Charts).
// The grid recedes (magra grid, 1.4:1), marks are the topic mark (3:1 or better on the card), labels are
// text-2 (4.5:1 or better). The latest value is stated above the plot with its date and marked with a dot;
// an uncertain point, the latest included, is drawn hollow in the mark colour, never faded.
// An average is drawn only with enough data, and always named. VoiceOver reads the latest value and the trend.

import Charts
import SwiftUI

/// One reading in a trend.
public struct MagraTrendPoint: Identifiable, Hashable, Sendable {
    public var id: Date { date }
    public let date: Date
    public let value: Double
    /// Estimated, low confidence or partial: drawn hollow, never faded.
    public let isUncertain: Bool

    public init(date: Date, value: Double, isUncertain: Bool = false) {
        self.date = date
        self.value = value
        self.isUncertain = isUncertain
    }
}

public struct MagraTrendChart: View {
    public enum Style: Sendable { case line, bars }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var plotHeight = MagraLayout.chartHeight
    @State private var isShown = false

    private let title: String
    private let points: [MagraTrendPoint]
    private let style: Style
    private let topic: MagraTopic
    private let unit: String?
    private let averageName: String?
    private let minimumAverageCount: Int
    private let format: @Sendable (Double) -> String

    /// - Parameters:
    ///   - title: what is measured, for VoiceOver ("Weekly attendance").
    ///   - points: oldest first.
    ///   - averageName: draws a named average line ("8-week average") when there are at least
    ///     `minimumAverageCount` certain points; nil draws none.
    ///   - format: the value as text without its unit ("83%", "7,256").
    public init(_ title: String, points: [MagraTrendPoint], style: Style = .line, topic: MagraTopic,
                unit: String? = nil, averageName: String? = nil, minimumAverageCount: Int = 7,
                format: @escaping @Sendable (Double) -> String) {
        self.title = title
        self.points = points.sorted { $0.date < $1.date }
        self.style = style
        self.topic = topic
        self.unit = unit
        self.averageName = averageName
        self.minimumAverageCount = minimumAverageCount
        self.format = format
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: MagraSpace.s) {
            if let latest = points.last {
                latestLine(latest)
                chart(latest: latest)
                    .frame(height: plotHeight)
                    .opacity(isShown ? 1 : 0)
                    .onAppear { withAnimation(MagraMotion.showcase(reduceMotion: reduceMotion)) { isShown = true } }
                if let average {
                    MagraComparison(average.name, value: format(average.value))
                }
            } else {
                Label(MagraTrust.unavailable.rawValue, systemImage: MagraTrust.unavailable.systemName)
                    .font(MagraType.bodyEmphasized)
                    .foregroundStyle(MagraColor.text2)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(accessibilitySummary)
    }

    // MARK: Parts

    private func latestLine(_ latest: MagraTrendPoint) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: MagraSpace.xs))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: MagraSpace.s))
        return layout {
            MagraValueText(value: latest.isUncertain ? "Estimated \(format(latest.value))" : format(latest.value),
                           numericValue: latest.value, unit: unit, font: MagraType.metricValue)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(latest.date.formatted(Self.dateStyle))
                .font(MagraType.footnote)
                .foregroundStyle(MagraColor.text2)
        }
    }

    private func chart(latest: MagraTrendPoint) -> some View {
        Chart {
            if let average {
                RuleMark(y: .value(average.name, average.value))
                    .foregroundStyle(MagraColor.text2)
                    .lineStyle(StrokeStyle(lineWidth: MagraLayout.hairlineWidth * 2, dash: [3, 3]))
            }
            ForEach(points) { point in
                switch style {
                case .line:
                    LineMark(x: .value("Date", point.date), y: .value(title, point.value))
                        .foregroundStyle(topic.mark)
                        .lineStyle(StrokeStyle(lineWidth: MagraLayout.chartLineWidth, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.monotone)
                case .bars:
                    BarMark(x: .value("Date", point.date, unit: .day), y: .value(title, point.value),
                            width: .ratio(Self.barWidthRatio))
                        .foregroundStyle(point.isUncertain ? Color.clear : topic.mark)
                        .clipShape(Self.barShape(for: point.value))
                }
            }
            ForEach(markedPoints(latest: latest)) { point in
                if style == .bars {
                    PointMark(x: .value("Date", point.date, unit: .day), y: .value(title, point.value))
                        .symbol { MagraChartMarker(color: topic.mark, hollow: point.isUncertain) }
                } else {
                    PointMark(x: .value("Date", point.date), y: .value(title, point.value))
                        .symbol { MagraChartMarker(color: topic.mark, hollow: point.isUncertain) }
                }
            }
        }
        .chartYScale(domain: .automatic(includesZero: style == .bars))
        .chartOverlay { proxy in
            if style == .bars { hollowBars(proxy) }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                AxisGridLine().foregroundStyle(MagraColor.grid)
                AxisValueLabel(format: .dateTime.day().month(.abbreviated))
                    .font(MagraType.caption)
                    .foregroundStyle(MagraColor.text2)
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(MagraColor.grid)
                AxisValueLabel {
                    if let number = value.as(Double.self) { Text(format(number)) }
                }
                .font(MagraType.caption)
                .foregroundStyle(MagraColor.text2)
            }
        }
    }

    /// Bars for uncertain readings, drawn as an outline in the mark colour over the plot. The geometry is the
    /// filled bar's: the same calendar-day interval on x (`BarMark(unit: .day)`), the same width ratio
    /// centred in it, and the same zero baseline on y, so a negative reading hangs below zero.
    private func hollowBars(_ proxy: ChartProxy) -> some View {
        GeometryReader { geometry in
            if let plot = proxy.plotFrame {
                let frame = geometry[plot]
                ForEach(points.filter(\.isUncertain)) { point in
                    if let day = Calendar.current.dateInterval(of: .day, for: point.date),
                       let start = proxy.position(forX: day.start),
                       let end = proxy.position(forX: day.end),
                       let y = proxy.position(forY: point.value),
                       let base = proxy.position(forY: 0.0) {
                        let width = (end - start) * Self.barWidthRatio
                        let height = max(abs(base - y), MagraLayout.chartMarkerStroke * 2)
                        Self.barShape(for: point.value)
                            .strokeBorder(topic.mark, lineWidth: MagraLayout.chartMarkerStroke)
                            .frame(width: width, height: height)
                            .position(x: frame.minX + (start + end) / 2, y: frame.minY + (y + base) / 2)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }

    /// A bar's share of its day slot.
    private static let barWidthRatio: CGFloat = 0.55

    /// Rounded at the value end: the top for a reading at or above zero, the bottom for a negative one.
    private static func barShape(for value: Double) -> UnevenRoundedRectangle {
        value < 0
            ? UnevenRoundedRectangle(bottomLeadingRadius: MagraRadius.chartBar, bottomTrailingRadius: MagraRadius.chartBar,
                                     style: .continuous)
            : UnevenRoundedRectangle(topLeadingRadius: MagraRadius.chartBar, topTrailingRadius: MagraRadius.chartBar,
                                     style: .continuous)
    }

    // MARK: Data

    /// The latest point always, and every uncertain point on a line (bars draw their own outline).
    private func markedPoints(latest: MagraTrendPoint) -> [MagraTrendPoint] {
        if style == .bars { return [latest] }
        return points.filter { $0.isUncertain || $0.id == latest.id }
    }

    private var average: (name: String, value: Double)? {
        guard let averageName else { return nil }
        let certain = points.filter { !$0.isUncertain }.map(\.value)
        guard certain.count >= max(minimumAverageCount, 1) else { return nil }
        return (averageName, certain.reduce(0, +) / Double(certain.count))
    }

    private var accessibilitySummary: String {
        guard let latest = points.last else { return MagraTrust.unavailable.rawValue }
        let unitSuffix = unit.map { " \($0)" } ?? ""
        var parts = ["\(latest.isUncertain ? "Estimated " : "")\(format(latest.value))\(unitSuffix) on \(latest.date.formatted(Self.dateStyle))"]
        if let first = points.first, first.id != latest.id {
            let change = latest.value - first.value
            let direction = change > 0 ? "Up" : (change < 0 ? "Down" : "No change")
            let amount = change == 0 ? "" : " \(format(abs(change)))\(unitSuffix)"
            parts.append("\(direction)\(amount) since \(first.date.formatted(Self.dateStyle))")
        }
        if let average { parts.append("\(average.name) \(format(average.value))\(unitSuffix)") }
        return parts.joined(separator: ". ")
    }

    private static let dateStyle = Date.FormatStyle.dateTime.day().month(.abbreviated).year()
}

/// The chart's point marker: a filled dot, or a hollow ring on the card fill for an uncertain reading.
struct MagraChartMarker: View {
    let color: Color
    let hollow: Bool
    var body: some View {
        ZStack {
            Circle().fill(hollow ? MagraColor.card : color)
            if hollow { Circle().strokeBorder(color, lineWidth: MagraLayout.chartMarkerStroke) }
        }
        .frame(width: MagraLayout.chartDot, height: MagraLayout.chartDot)
    }
}
