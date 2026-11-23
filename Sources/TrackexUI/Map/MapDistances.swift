import Foundation
import TrackexCore

/// Distance per day from the days list, summed per year and per month for the time strip's bars.
public struct MapDistances: Sendable, Equatable {
    public private(set) var byDay: [LocalDay: Double] = [:]
    public private(set) var byYear: [Int: Double] = [:]
    /// Keyed by `year * 100 + month`.
    private var byMonth: [Int: Double] = [:]

    public init() {}

    public init(_ summaries: [DaySummary]) {
        for summary in summaries {
            let date = summary.date
            byDay[date, default: 0] += summary.distanceMetres
            byYear[date.year, default: 0] += summary.distanceMetres
            byMonth[date.year * 100 + date.month, default: 0] += summary.distanceMetres
        }
    }

    public var isEmpty: Bool { byDay.isEmpty }

    public func year(_ year: Int) -> Double { byYear[year] ?? 0 }

    public func month(_ month: Int, of year: Int) -> Double { byMonth[year * 100 + month] ?? 0 }

    public func day(_ day: LocalDay) -> Double { byDay[day] ?? 0 }

    /// The largest month total of `year`, the scale of its month bars.
    public func longestMonth(of year: Int) -> Double {
        (1...12).map { month($0, of: year) }.max() ?? 0
    }

    /// The largest day of `month` in `year`, the scale of its calendar dots.
    public func longestDay(in month: Int, of year: Int) -> Double {
        byDay.filter { $0.key.year == year && $0.key.month == month }.values.max() ?? 0
    }

    /// Splits `first...last` into windows of at most ten calendar years (at most 3653 days).
    static func windows(from first: LocalDay, to last: LocalDay) -> [(LocalDay, LocalDay)] {
        var result: [(LocalDay, LocalDay)] = []
        var start = first
        while start <= last {
            let decadeEnd = LocalDay(year: start.year + 9, month: 12, day: 31) ?? last
            let end = min(decadeEnd, last)
            result.append((start, end))
            guard let next = LocalDay(year: start.year + 10, month: 1, day: 1) else { break }
            start = next
        }
        return result
    }
}
