import SwiftUI
import TrackexUI

/// One of the day's readings: its title, the value shown and the value VoiceOver reads.
struct DayFigure: Identifiable {
    let title: String
    let value: String
    /// What VoiceOver reads as the value: full units, and "not available" for a missing speed.
    let spoken: String

    var id: String { title }

    /// The three readings under the date and the four of Day details (with Mean speed).
    static func all(_ stats: DayStats, includeMean: Bool) -> [DayFigure] {
        var items = [
            DayFigure(
                title: "Distance", value: DayFormat.distance(stats.distanceMetres),
                spoken: DayFormat.distanceSpoken(stats.distanceMetres)),
            DayFigure(
                title: "Duration", value: DayFormat.duration(stats.durationSeconds),
                spoken: DayFormat.durationSpoken(stats.durationSeconds)),
            DayFigure(title: "Max speed", value: DayFormat.speed(stats.maxSpeed), spoken: DayFormat.speedSpoken(stats.maxSpeed))
        ]
        if includeMean {
            items.append(DayFigure(
                title: "Mean speed", value: DayFormat.speed(stats.meanSpeed), spoken: DayFormat.speedSpoken(stats.meanSpeed)))
        }
        return items
    }
}

/// Day details' four readings: 2 x 2, one column when a label or value needs the width.
struct DayFigureGrid: View {
    let stats: DayStats

    var body: some View {
        let items = DayFigure.all(stats, includeMean: true)
        ViewThatFits(in: .horizontal) {
            grid(items, columns: 2)
            grid(items, columns: 1)
        }
    }

    private func grid(_ items: [DayFigure], columns: Int) -> some View {
        VStack(spacing: TTSpace.m) {
            ForEach(Array(DayFigureLayout.rows(items, columns: columns).enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: TTSpace.m) {
                    ForEach(row) { item in
                        figure(item)
                            .fixedSize(horizontal: columns > 1, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }

    private func figure(_ item: DayFigure) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.value).font(TTType.metricSecondaryValue).foregroundStyle(Color.textPrimary)
            Text(item.title).font(TTType.caption).foregroundStyle(Color.textSecondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title)
        .accessibilityValue(item.spoken)
    }
}
