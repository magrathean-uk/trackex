import Foundation
import TrackexCore

/// The Days summary (docs/design/DESIGN.md, "Days"): this month's and this year's totals, the longest and
/// fastest day and the longest run of consecutive recorded dates, all from one complete day index. Distances
/// are summed unrounded; ties go to the most recent date; unknown speeds never count as fastest.
public struct DaysSummary: Equatable, Sendable {
    public struct Period: Equatable, Sendable {
        public var days: Int
        public var metres: Double

        public init(days: Int, metres: Double) {
            self.days = days
            self.metres = metres
        }
    }

    public struct Streak: Equatable, Sendable {
        public var length: Int
        /// The last date of the run.
        public var end: LocalDay
    }

    public var thisMonth: Period
    public var thisYear: Period
    public var longest: DaySummary?
    public var fastest: DaySummary?
    public var streak: Streak?
    /// An area deletion the hub has not confirmed may still be counted in some day's figures: the totals
    /// and records show "Updating" instead of figures until it is.
    public var updating: Bool

    /// `days` may hold a date more than once (overlapping windows); each date counts once, its last entry wins.
    public init(days: [DaySummary], today: LocalDay, calendar: Calendar = Calendar(identifier: .gregorian)) {
        var unique: [LocalDay: DaySummary] = [:]
        for day in days { unique[day.date] = day }
        let sorted = unique.values.sorted { $0.date < $1.date }
        updating = sorted.contains(where: \.figuresPending)

        let monthRange = Self.period(.month, containing: today, calendar: calendar)
        let yearRange = Self.period(.year, containing: today, calendar: calendar)
        let month = sorted.filter { monthRange?.contains($0.date) ?? ($0.date.year == today.year && $0.date.month == today.month) }
        let year = sorted.filter { yearRange?.contains($0.date) ?? ($0.date.year == today.year) }
        thisMonth = Period(days: month.count, metres: month.reduce(0) { $0 + $1.distanceMetres })
        thisYear = Period(days: year.count, metres: year.reduce(0) { $0 + $1.distanceMetres })

        // Ascending order with >= keeps the most recent of equal values.
        longest = sorted.reduce(nil) { best, day in
            guard let best else { return day }
            return day.distanceMetres >= best.distanceMetres ? day : best
        }
        fastest = sorted.reduce(nil) { best, day in
            guard let speed = day.maxSpeed else { return best }
            guard let best, let bestSpeed = best.maxSpeed else { return day }
            return speed >= bestSpeed ? day : best
        }

        var best: Streak?
        var run = 0
        var previous: LocalDay?
        for day in sorted {
            if let previous, Self.next(previous) == day.date { run += 1 } else { run = 1 }
            if run >= (best?.length ?? 0) { best = Streak(length: run, end: day.date) }
            previous = day.date
        }
        streak = best
    }

    /// The civil date after `day`, across month, year and daylight-saving boundaries.
    public static func next(_ day: LocalDay) -> LocalDay? {
        guard let date = civilCalendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day)),
              let following = civilCalendar.date(byAdding: .day, value: 1, to: date) else { return nil }
        let parts = civilCalendar.dateComponents([.year, .month, .day], from: following)
        guard let year = parts.year, let month = parts.month, let dayOfMonth = parts.day else { return nil }
        return LocalDay(year: year, month: month, day: dayOfMonth)
    }

    /// Civil dates have no daylight saving, so they are counted in UTC. Made once: `next` runs for every recorded day.
    static let civilCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    private static func period(_ component: Calendar.Component, containing day: LocalDay, calendar: Calendar) -> Range<LocalDay>? {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        guard let date = gregorian.date(from: DateComponents(year: day.year, month: day.month, day: day.day, hour: 12)),
              let interval = calendar.dateInterval(of: component, for: date) else { return nil }
        let start = today(interval.start, calendar: calendar)
        let end = today(interval.end, calendar: calendar)
        return start < end ? start..<end : nil
    }

    /// Today's Gregorian civil date in `calendar`'s time zone.
    public static func today(_ now: Date = .now, calendar: Calendar = .current) -> LocalDay {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        let parts = gregorian.dateComponents([.year, .month, .day], from: now)
        return LocalDay(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1)
            ?? LocalDay(year: 1970, month: 1, day: 1)!  // swiftlint:disable:this force_unwrapping
    }
}

/// One calendar month of Days rows, newest date first.
public struct DaysMonth: Identifiable, Equatable, Sendable {
    public var year: Int
    public var month: Int
    public var days: [DaySummary]

    public var id: String { String(format: "%04d-%02d", year, month) }

    /// Unique dates grouped by civil month and year, newest month and newest date first.
    public static func groups(_ days: [DaySummary]) -> [DaysMonth] {
        var unique: [LocalDay: DaySummary] = [:]
        for day in days { unique[day.date] = day }
        let sorted = unique.values.sorted { $0.date > $1.date }
        var result: [DaysMonth] = []
        for day in sorted {
            if let last = result.last, last.year == day.date.year, last.month == day.date.month {
                result[result.count - 1].days.append(day)
            } else {
                result.append(DaysMonth(year: day.date.year, month: day.date.month, days: [day]))
            }
        }
        return result
    }
}
