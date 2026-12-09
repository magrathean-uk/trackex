import Foundation
import TrackexCore
import TrackexUI

/// Days' words and numbers: shown text and the full spoken form. Distances and speeds follow the region's
/// measurement system through `DayFormat`, as Day details and the map do (item 4: no in-app units choice).
enum DaysText {
    private static let civilCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    private static var civilFormat: Date.FormatStyle {
        let calendar = civilCalendar
        return Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone)
    }

    static func date(_ day: LocalDay) -> Date? {
        civilCalendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12))
    }

    /// "Tue 24 Nov": a row under its month heading, which already names the year (A1). VoiceOver keeps the full
    /// date through `rowLabel`.
    static func rowDate(_ day: LocalDay) -> String {
        date(day)?.formatted(civilFormat.weekday(.abbreviated).day().month(.abbreviated)) ?? day.description
    }

    /// "Tuesday 24 November 2026".
    static func fullDate(_ day: LocalDay) -> String {
        date(day)?.formatted(civilFormat.weekday(.wide).day().month(.wide).year()) ?? day.description
    }

    /// "24 Nov 2026".
    static func shortDate(_ day: LocalDay) -> String {
        date(day)?.formatted(civilFormat.day().month(.abbreviated).year()) ?? day.description
    }

    /// "November 2026".
    static func month(_ group: DaysMonth) -> String {
        let components = DateComponents(year: group.year, month: group.month, day: 1, hour: 12)
        return civilCalendar.date(from: components)?.formatted(civilFormat.month(.wide).year()) ?? group.id
    }

    static func distance(_ metres: Double, locale: Locale = .autoupdatingCurrent) -> String {
        DayFormat.distance(metres, locale: locale)
    }

    static func spokenDistance(_ metres: Double, locale: Locale = .autoupdatingCurrent) -> String {
        DayFormat.distanceSpoken(metres, locale: locale)
    }

    static func duration(_ seconds: Int) -> String {
        let minutes = max(0, seconds) / 60
        if minutes < 60 { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }

    static func spokenDuration(_ seconds: Int) -> String {
        let minutes = max(0, seconds) / 60
        let hours = minutes / 60, rest = minutes % 60
        let hourText = hours == 1 ? "1 hour" : "\(hours) hours"
        let minuteText = rest == 1 ? "1 minute" : "\(rest) minutes"
        if hours == 0 { return minuteText }
        return rest == 0 ? hourText : "\(hourText) \(minuteText)"
    }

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
