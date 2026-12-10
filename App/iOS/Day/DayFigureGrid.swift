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

/// Day details' four readings as magra metric tiles: two columns on a compact width, one at accessibility
/// sizes. The value and its unit are split; a missing speed reads "Unavailable", never a dash.
struct DayFigureGrid: View {
    let stats: DayStats
    @Environment(\.locale) private var locale

    var body: some View {
        MagraMetricGrid {
            ForEach(DayFigure.all(stats, includeMean: true, locale: locale)) { item in
                tile(item)
            }
        }
    }

    private func tile(_ item: DayFigure) -> some View {
        let missing = item.value == "-"
        let parts = missing ? (value: "Unavailable", unit: String?.none) : FigureText.split(item.value)
        return MagraMetricTile(item.title, icon: Self.icon(item.title), value: parts.value, unit: parts.unit)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.title)
            .accessibilityValue(item.spoken)
    }

    /// N6: each reading its own glyph; Max and Mean speed no longer share one.
    private static func icon(_ title: String) -> MagraIcon {
        switch title {
        case "Distance": .mapPin
        case "Duration": .clock
        case "Max speed": .award
        default: .chartColumn
        }
    }
}
