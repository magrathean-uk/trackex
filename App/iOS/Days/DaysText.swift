import Foundation
import TrackexCore
import TrackexUI

/// Days' words and numbers: shown text and the full spoken form. Distances and speeds follow the region's
/// measurement system through `DayFormat`, as Day details and the map do (item 4: no in-app units choice).
enum DaysText {
    /// "Tue 24 Nov": a row under its month heading, which already names the year (A1). VoiceOver keeps the full
    /// date through `rowLabel`. Dates come from `TrackexDateText`, the one civil-date rule of Days and Day (#306).
    static func rowDate(_ day: LocalDay) -> String { TrackexDateText.rowDate(day) }

    /// "Tuesday 24 November 2026".
    static func fullDate(_ day: LocalDay) -> String { TrackexDateText.fullDate(day) }

    /// "24 Nov 2026".
    static func shortDate(_ day: LocalDay) -> String { TrackexDateText.shortDate(day) }

    /// "November 2026".
    static func month(_ group: DaysMonth) -> String {
        TrackexDateText.monthTitle(year: group.year, month: group.month) ?? group.id
    }

    static func distance(_ metres: Double, locale: Locale = .autoupdatingCurrent) -> String {
        DayFormat.distance(metres, locale: locale)
    }

    static func spokenDistance(_ metres: Double, locale: Locale = .autoupdatingCurrent) -> String {
        DayFormat.distanceSpoken(metres, locale: locale)
    }

    /// The one duration rule (`DayFormat.duration`): "<1 min", "45 min", "1 h", "1 h 15 min".
    static func duration(_ seconds: Int) -> String { DayFormat.duration(Double(seconds)) }

    static func spokenDuration(_ seconds: Int) -> String { DayFormat.durationSpoken(Double(seconds)) }

    /// "38 km/h", or a dash when no speed is known.
    static func speed(_ metresPerSecond: Double?, locale: Locale = .autoupdatingCurrent) -> String {
        DayFormat.speed(metresPerSecond, locale: locale)
    }

    static func spokenSpeed(_ metresPerSecond: Double?, locale: Locale = .autoupdatingCurrent) -> String {
        guard let metresPerSecond, metresPerSecond >= 0 else { return "Not available" }
        return DayFormat.speedSpoken(metresPerSecond, locale: locale)
    }

    static func dayCount(_ count: Int) -> String { count == 1 ? "1 day" : "\(count) days" }

    /// The row's one spoken label.
    /// In place of figures that may still count points of an area deletion the hub has not confirmed.
    static let updating = "Updating"

    static func rowLabel(_ day: DaySummary) -> String {
        if day.figuresPending { return "\(fullDate(day.date)), \(updating)" }
        return "\(fullDate(day.date)), distance \(spokenDistance(day.distanceMetres)), "
            + "duration \(spokenDuration(day.durationSeconds)), maximum speed \(spokenSpeed(day.maxSpeed))"
    }
}
