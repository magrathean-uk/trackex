import Foundation
import TrackexCore

/// The map's period choice: every day, or the days of one year, month or day.
public enum MapPeriod: String, CaseIterable, Sendable, Identifiable {
    case allTime
    case year
    case month
    case day

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .allTime: "All time"
        case .year: "Year"
        case .month: "Month"
        case .day: "Day"
        }
    }
}

/// Selects the days the map draws. It filters days already loaded, so changing it needs no request.
public struct MapPeriodFilter: Sendable, Hashable {
    public var period: MapPeriod
    /// A day inside the selected year, month or day; nil until the map knows a day with data.
    public var anchor: LocalDay?

    public init(period: MapPeriod = .allTime, anchor: LocalDay? = nil) {
        self.period = period
        self.anchor = anchor
    }

    /// True when `day` lies in the selected period. Every day is in all time; without an anchor no
    /// day is in a year, month or day.
    public func contains(_ day: LocalDay) -> Bool {
        if period == .allTime { return true }
        guard let anchor else { return false }
        return Self.bucket(day, period) == Self.bucket(anchor, period)
    }

    /// The anchor of the nearest earlier (`direction < 0`) or later (`direction > 0`) period that
    /// holds a day of `days`: the latest such day going back, the earliest going forward. Nil for
    /// all time, without an anchor, or when no such period holds data.
    public func stepped(_ direction: Int, through days: [LocalDay]) -> LocalDay? {
        guard period != .allTime, direction != 0, let anchor else { return nil }
        let current = Self.bucket(anchor, period)
        if direction < 0 {
            return days.filter { Self.bucket($0, period) < current }.max()
        }
        return days.filter { Self.bucket($0, period) > current }.min()
    }

    /// The selected period in words: "All time", "2026", "November 2026" or "13 November 2026".
    public var title: String {
        guard period != .allTime else { return MapPeriod.allTime.title }
        guard let anchor else { return period.title }
        switch period {
        case .allTime: return MapPeriod.allTime.title
        case .year: return String(anchor.year)
        case .month: return Self.format(anchor, .dateTime.month(.wide).year())
        case .day: return Self.format(anchor, .dateTime.day().month(.wide).year())
        }
    }

    /// Year, month and day, with the parts finer than the period zeroed, so equal buckets mean the
    /// same period and the order of buckets is the order of periods.
    private static func bucket(_ day: LocalDay, _ period: MapPeriod) -> Int {
        switch period {
        case .allTime: 0
        case .year: day.year * 10_000
        case .month: day.year * 10_000 + day.month * 100
        case .day: day.year * 10_000 + day.month * 100 + day.day
        }
    }

    /// Formats a local day in UTC, so the device's time zone cannot move it to a neighbour.
    private static func format(_ day: LocalDay, _ style: Date.FormatStyle) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let components = DateComponents(year: day.year, month: day.month, day: day.day, hour: 12)
        var style = style
        style.timeZone = .gmt
        return (calendar.date(from: components) ?? .distantPast).formatted(style)
    }
}
