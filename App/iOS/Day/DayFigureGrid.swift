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

/// Day details' four readings as list rows: a symbol and title, the value trailing in tabular figures. A missing
/// speed reads "Unavailable", never a dash.
struct DayFigureRows: View {
    let stats: DayStats
    @Environment(\.locale) private var locale

    var body: some View {
        ForEach(DayFigure.all(stats, includeMean: true, locale: locale)) { item in
            LabeledContent {
                Text(item.value == "-" ? "Unavailable" : item.value).monospacedDigit()
            } label: {
                Label(item.title, systemImage: Self.symbol(item.title))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.title)
            .accessibilityValue(item.spoken)
        }
    }

    /// N6: each reading its own glyph; Max and Mean speed no longer share one.
    private static func symbol(_ title: String) -> String {
        switch title {
        case "Distance": "point.topleft.down.to.point.bottomright.curvepath"
        case "Duration": "clock"
        case "Max speed": "gauge.with.dots.needle.100percent"
        default: "gauge.with.dots.needle.50percent"
        }
    }
}
