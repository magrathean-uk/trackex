import Foundation
import TrackexCore
import TrackexUI

extension DaysModel {
    /// Above this many changed days a year is read whole rather than day by day.
    static let mostDayReads = 5

    /// The track reads that bring the thumbnails up to date, newest first: a year of which nothing has been read is
    /// asked for whole; in a year already held only the changed days are, unless they are many. A point uploaded
    /// while Days is open changes today alone, and must not fetch the year's routes again.
    static func tracksToRead(_ days: [DaySummary], readWith summaries: [LocalDay: DaySummary]) -> [TrackPeriod] {
        let changed = Dictionary(grouping: Set(days.filter { summaries[$0.date] != $0 }.map(\.date)), by: \.year)
        let held = Set(summaries.keys.map(\.year))
        return changed.sorted { $0.key > $1.key }.flatMap { year, dates -> [TrackPeriod] in
            guard held.contains(year), dates.count <= mostDayReads else { return [.year(year)] }
            return dates.sorted(by: >).map { .day($0) }
        }
    }
}

/// Reads the thumbnails' routes at the coarsest level, one period after the other.
@MainActor
struct DaysTrackReader {
    struct Read {
        var tracks: [LocalDay: DayTrack] = [:]
        var readAt: [LocalDay: Date] = [:]
        /// The listed days that lie in a complete answer of the hub: one of them without a track has no route. A saved
        /// or partial answer covers nothing, so its days are asked for again.
        var covered: Set<LocalDay> = []
        /// How many of the reads were answered.
        var answered = 0
    }

    let history: any HistoryReading

    /// Stops asking when `isCurrent` says that a newer pass has replaced this one.
    func read(_ periods: [TrackPeriod], listed: Set<LocalDay>, isCurrent: @MainActor () -> Bool) async -> Read {
        var read = Read()
        // Grouped at the first whole year asked for: a changed day is only looked up.
        lazy var byYear = Dictionary(grouping: listed, by: \.year)
        for period in periods {
            guard isCurrent() else { break }
            guard let value = try? await history.tracks(period: period, level: MapSimplification.coarsest) else { continue }
            for track in value.value.days where Self.period(period, holds: track.date) {
                read.tracks[track.date] = track
                read.readAt[track.date] = value.dayFetchedAt[track.date] ?? value.fetchedAt
            }
            read.answered += 1
            if value.origin == .hub, !value.incomplete {
                switch period {
                case let .day(day): if listed.contains(day) { read.covered.insert(day) }
                case let .year(year): read.covered.formUnion(byYear[year] ?? [])
                case .all, .month: read.covered.formUnion(listed.filter { Self.period(period, holds: $0) })
                }
            }
        }
        return read
    }

    private static func period(_ period: TrackPeriod, holds date: LocalDay) -> Bool {
        switch period {
        case .all: true
        case let .year(year): date.year == year
        case let .month(year, month): date.year == year && date.month == month
        case let .day(day): date == day
        }
    }
}
