import Foundation
import TrackexCore

/// The time strip's choices: the period filter over the loaded days.
extension MapModel {
    public func selectPeriod(_ period: MapPeriod) {
        filter.period = period
        if filter.anchor == nil { filter.anchor = allDays.last?.date }
    }

    /// Time strip: every day.
    public func chooseAllTime() {
        filter.period = .allTime
    }

    /// Time strip: the year, anchored on its latest day with data. A year without data is ignored.
    public func choose(year: Int) {
        guard let anchor = allDays.last(where: { $0.date.year == year })?.date else { return }
        filter = MapPeriodFilter(period: .year, anchor: anchor)
    }

    /// Time strip: a month of the selected year, anchored on its latest day with data. A month
    /// without data, or no year selected, is ignored.
    public func choose(month: Int) {
        guard filter.period != .allTime, let year = filter.anchor?.year,
              let anchor = allDays.last(where: { $0.date.year == year && $0.date.month == month })?.date
        else { return }
        filter = MapPeriodFilter(period: .month, anchor: anchor)
    }

    /// Time strip: one day with data; a day without data is ignored.
    public func choose(day: LocalDay) {
        guard hasData(day) else { return }
        filter = MapPeriodFilter(period: .day, anchor: day)
    }

    /// Moves to the nearest earlier or later period that has data.
    public func step(_ direction: Int) {
        guard let anchor = filter.stepped(direction, through: allDays.map(\.date)) else { return }
        filter.anchor = anchor
    }
}
