import Foundation
import TrackexCore

/// Dates as the pills show them. The app speaks UK English only, so names and order are fixed
/// ("Sat 7 Nov 2026", docs/design/mockups/day.html) rather than taken from the device locale.
public enum TrackexDateText {
    /// A local day as weekday, day, month and year: "Sat 7 Nov 2026". Formatted at noon UTC, so the
    /// device's time zone cannot move it to a neighbour.
    public static func dayTitle(_ day: LocalDay) -> String {
        let date = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12))
        return (date ?? .distantPast).formatted(dayStyle)
    }

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    private static let dayStyle = Date.VerbatimFormatStyle(
        format: "\(weekday: .abbreviated) \(day: .defaultDigits) \(month: .abbreviated) \(year: .defaultDigits)",
        locale: Locale(identifier: "en_GB"), timeZone: .gmt, calendar: calendar)
}
