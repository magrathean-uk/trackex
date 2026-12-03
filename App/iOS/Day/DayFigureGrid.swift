import SwiftUI
import TrackexCore
import TrackexUI

/// One of the day's readings: its title, the value shown and the value VoiceOver reads.
struct DayFigure: Identifiable {
    let title: String
    let value: String
    /// What VoiceOver reads as the value: full units, and "not available" for a missing speed.
    let spoken: String

    var id: String { title }

    /// The three readings under the date and the four of Day details (with Mean speed), in `locale`'s units
    /// (the shell's locale follows the Distance units picker).
    static func all(_ stats: DayStats, includeMean: Bool, locale: Locale = .autoupdatingCurrent) -> [DayFigure] {
        var items = [
            DayFigure(
                title: "Distance", value: DayFormat.distance(stats.distanceMetres, locale: locale),
                spoken: DayFormat.distanceSpoken(stats.distanceMetres, locale: locale)),
            DayFigure(
                title: "Duration", value: DayFormat.duration(stats.durationSeconds),
                spoken: DayFormat.durationSpoken(stats.durationSeconds)),
            DayFigure(
                title: "Max speed", value: DayFormat.speed(stats.maxSpeed, locale: locale),
                spoken: DayFormat.speedSpoken(stats.maxSpeed, locale: locale))
        ]
        if includeMean {
            items.append(DayFigure(
                title: "Mean speed", value: DayFormat.speed(stats.meanSpeed, locale: locale),
                spoken: DayFormat.speedSpoken(stats.meanSpeed, locale: locale)))
        }
        return items
    }
}

/// Day details' four readings: 2 x 2, one column when a label or value needs the width.
struct DayFigureGrid: View {
    let stats: DayStats
    @Environment(\.locale) private var locale

    var body: some View {
        let items = DayFigure.all(stats, includeMean: true, locale: locale)
        ViewThatFits(in: .horizontal) {
            grid(items, columns: 2)
            grid(items, columns: 1)
        }
    }

    private func grid(_ items: [DayFigure], columns: Int) -> some View {
        VStack(spacing: MagraSpace.m) {
            ForEach(Array(DayFigureLayout.rows(items, columns: columns).enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: MagraSpace.m) {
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
            Text(item.value).font(TrackexType.metricSecondaryValue).foregroundStyle(Color.textPrimary)
            Text(item.title).font(TrackexType.caption).foregroundStyle(Color.textSecondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.title)
        .accessibilityValue(item.spoken)
    }
}
