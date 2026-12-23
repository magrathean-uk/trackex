import Foundation
import TrackexCore

/// "Go to Date" in the Days list and the choosers of Settings > Data: the range the date picker offers and the recorded
/// day nearest the date chosen.
public enum DayJump {
    /// The recorded day fewest civil days from `target`; of two as near, the newer. Nil without days.
    public static func nearest(to target: LocalDay, in days: [DaySummary]) -> LocalDay? {
        var before: LocalDay?, after: LocalDay?
        for date in days.map(\.date) {
            if date <= target { before = max(before ?? date, date) }
            if date >= target { after = min(after ?? date, date) }
        }
        guard let before, let after else { return before ?? after }
        guard let back = distance(before, target), let ahead = distance(target, after) else { return after }
        return back < ahead ? before : after
    }

    /// From the start of the oldest recorded day to the newest, in `calendar`'s time zone; nil without days.
    public static func range(_ days: [DaySummary], calendar: Calendar = .current) -> ClosedRange<Date>? {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let dates = days.map(\.date)
        guard let oldest = dates.min(), let newest = dates.max(),
              let first = noon(oldest, gregorian), let last = noon(newest, gregorian) else { return nil }
        return gregorian.startOfDay(for: first)...last
    }

    private static func distance(_ from: LocalDay, _ to: LocalDay) -> Int? {
        guard let start = noon(from, DaysSummary.civilCalendar), let end = noon(to, DaysSummary.civilCalendar) else { return nil }
        return DaysSummary.civilCalendar.dateComponents([.day], from: start, to: end).day
    }

    private static func noon(_ day: LocalDay, _ calendar: Calendar) -> Date? {
        calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12))
    }
}
