import SwiftUI
import TrackexUI

/// The day strip's figures: three in a row when collapsed, a 2x2 grid with Mean speed when expanded.
struct DayFigureGrid: View {
    let stats: DayStats
    let expanded: Bool

    var body: some View {
        var items = [
            (title: "Distance", value: DayFormat.distance(stats.distanceMetres)),
            (title: "Duration", value: DayFormat.duration(stats.durationSeconds)),
            (title: "Max speed", value: DayFormat.speed(stats.maxSpeed))
        ]
        if expanded { items.append((title: "Mean speed", value: DayFormat.speed(stats.meanSpeed))) }
        let rows = DayFigureLayout.rows(items, expanded: expanded)
        let padding = DayFigureLayout.columns(expanded: expanded)
        return VStack(spacing: TTSpace.m) {
            ForEach(rows.indices, id: \.self) { row in
                HStack(alignment: .top) {
                    ForEach(rows[row].indices, id: \.self) { column in
                        figure(rows[row][column].title, rows[row][column].value)
                    }
                    // A short last row keeps its figures the same width as the rows above.
                    ForEach(0..<(padding - rows[row].count), id: \.self) { _ in
                        Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
                    }
                }
            }
        }
    }

    private func figure(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: TTSpace.xs) {
            Text(title).font(TTType.caption).foregroundStyle(Color.textSecondary)
            Text(value).font(expanded ? TTType.metricValue : TTType.metricSecondaryValue)
                .minimumScaleFactor(0.7).lineLimit(2)  // two lines at the largest text size, never cut off
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
