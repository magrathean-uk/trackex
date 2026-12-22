import Foundation
import TrackexCore

/// Dates as the pills show them. The app speaks UK English only, so names and order are fixed
/// ("Sat 7 Nov 2026", docs/design/mockups/day.html) rather than taken from the device locale. Days, the records,
/// Day details and the spoken forms all take their dates from here (#306): a civil day, formatted at noon UTC, so
/// neither the device's time zone nor its region can move or reword it.
public enum TrackexDateText {
    /// A local day as weekday, day, month and year: "Sat 7 Nov 2026". Formatted at noon UTC, so the
    /// device's time zone cannot move it to a neighbour.
    public static func dayTitle(_ day: LocalDay) -> String {
        let date = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12))
        return (date ?? .distantPast).formatted(dayStyle)
    }

    /// "Tue 24 Nov": a Days row under its month heading, which already names the year.
    public static func rowDate(_ day: LocalDay) -> String {
        format(day, rowStyle) ?? day.description
    }

    /// "Tuesday 24 November 2026": the spoken and long form.
    public static func fullDate(_ day: LocalDay) -> String {
        format(day, fullStyle) ?? day.description
    }

    /// "24 Nov 2026": the record rows' date.
    public static func shortDate(_ day: LocalDay) -> String {
        format(day, shortStyle) ?? day.description
    }

    /// "November 2026": a Days month heading; nil for a month that does not exist.
    public static func monthTitle(year: Int, month: Int) -> String? {
        calendar.date(from: DateComponents(year: year, month: month, day: 1, hour: 12)).map { $0.formatted(monthStyle) }
    }

    private static func format(_ day: LocalDay, _ style: Date.VerbatimFormatStyle) -> String? {
        calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12)).map { $0.formatted(style) }
    }

    private static func verbatim(_ format: Date.FormatString) -> Date.VerbatimFormatStyle {
        Date.VerbatimFormatStyle(format: format, locale: Locale(identifier: "en_GB"), timeZone: .gmt, calendar: calendar)
    }

    private static let rowStyle = verbatim("\(weekday: .abbreviated) \(day: .defaultDigits) \(month: .abbreviated)")
    private static let fullStyle = verbatim("\(weekday: .wide) \(day: .defaultDigits) \(month: .wide) \(year: .defaultDigits)")
    private static let shortStyle = verbatim("\(day: .defaultDigits) \(month: .abbreviated) \(year: .defaultDigits)")
    private static let monthStyle = verbatim("\(month: .wide) \(year: .defaultDigits)")

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    private static let dayStyle = Date.VerbatimFormatStyle(
        format: "\(weekday: .abbreviated) \(day: .defaultDigits) \(month: .abbreviated) \(year: .defaultDigits)",
        locale: Locale(identifier: "en_GB"), timeZone: .gmt, calendar: calendar)
}
