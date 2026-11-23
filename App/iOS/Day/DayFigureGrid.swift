import SwiftUI
import TrackexUI

/// The day strip's figures: three in a row when collapsed, a 2x2 grid with Mean speed when expanded.
struct DayFigureGrid: View {
    struct Figure {
        let title: String
        let value: String
        /// What VoiceOver reads as the value.
        let spoken: String

        init(title: String, value: String, spoken: String) {
            self.title = title
            self.value = value
            self.spoken = spoken
        }

        /// A speed: a dash when unavailable, which VoiceOver reads as "not available".
        init(title: String, speed: Double?) {
            self.init(title: title, value: DayFormat.speed(speed), spoken: DayFormat.speedSpoken(speed))
        }

        /// A figure VoiceOver reads as it is shown.
        init(title: String, text: String) { self.init(title: title, value: text, spoken: text) }
    }

    let stats: DayStats
    let expanded: Bool

    var body: some View {
        var items = [
            Figure(title: "Distance", text: DayFormat.distance(stats.distanceMetres)),
            Figure(title: "Duration", text: DayFormat.duration(stats.durationSeconds)),
            Figure(title: "Max speed", speed: stats.maxSpeed)
        ]
        if expanded {
            items.append(Figure(title: "Mean speed", speed: stats.meanSpeed))
        }
        let rows = DayFigureLayout.rows(items, expanded: expanded)
        let padding = DayFigureLayout.columns(expanded: expanded)
        return VStack(spacing: TTSpace.m) {
            ForEach(rows.indices, id: \.self) { row in
                HStack(alignment: .top) {
                    ForEach(rows[row].indices, id: \.self) { column in
                        figure(rows[row][column])
                    }
                    // A short last row keeps its figures the same width as the rows above.
                    ForEach(0..<(padding - rows[row].count), id: \.self) { _ in
                        Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
                    }
                }
            }
        }
    }

    private func figure(_ item: Figure) -> some View {
        VStack(alignment: .leading, spacing: TTSpace.xs) {
            Text(item.title).font(TTType.caption).foregroundStyle(Color.textSecondary)
            Text(item.value).font(expanded ? TTType.metricValue : TTType.metricSecondaryValue)
                .minimumScaleFactor(0.7).lineLimit(2)  // two lines at the largest text size, never cut off
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title)
        .accessibilityValue(item.spoken)  // an unavailable speed reads "not available", not a dash
    }
}
