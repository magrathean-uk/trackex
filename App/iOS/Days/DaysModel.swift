import Foundation
import Observation
import TrackexCore
import TrackexUI

/// The Days list's data: the complete, tombstone-filtered day index read window by window, each day's
/// simplified track for its thumbnail and the clip circles the map uses. A refresh keeps known content on
/// screen; an error never becomes an empty success.
@MainActor
@Observable
final class DaysModel {
    enum Phase: Equatable {
        /// First load, nothing to show yet.
        case loading
        case ready
        /// Nothing could be read and nothing is saved.
        case failed
    }

    private(set) var phase: Phase = .loading
    private(set) var days: [DaySummary] = []
    private(set) var tracks: [LocalDay: DayTrack] = [:]
    private(set) var clipCircles: [ZoneCircle] = []
    /// Where the shown snapshot came from; `.cache` means the saved days.
    private(set) var origin: HistoryOrigin?
    private(set) var fetchedAt: Date?
    private(set) var cacheCause: HistoryCacheCause?
    /// Bumped on every finished read, so VoiceOver can announce a change once.
    private(set) var revision = 0
    /// True when the last read ended while the phone knew it had no network path ("Offline").
    private(set) var offline = false

    private let history: any HistoryReading
    private let zones: (any ZoneStoring)?
    private let isOffline: @MainActor () -> Bool
    private var loading = false

    init(
        history: any HistoryReading, zones: (any ZoneStoring)?,
        isOffline: @escaping @MainActor () -> Bool = { NetworkPath.shared.isOffline }
    ) {
        self.history = history
        self.zones = zones
        self.isOffline = isOffline
    }

    var months: [DaysMonth] { DaysMonth.groups(days) }

    func summary(today: LocalDay = DaysSummary.today()) -> DaysSummary { DaysSummary(days: days, today: today) }

    var isSaved: Bool { origin == .cache }

    /// Reads the tracks, the clip circles and every window of the day index. One read runs at a time.
    func load() async {
        guard !loading else { return }
        loading = true
        defer {
            loading = false
            // Read when the result arrives, so the wording matches the connection at that moment.
            offline = isOffline()
            revision += 1
        }
        let trackSet: HistoryValue<TrackSet>
        do {
            trackSet = try await history.tracks(period: .all, level: MapSimplification.coarsest)
        } catch {
            if phase != .ready { phase = .failed }
            return
        }
        let dates = trackSet.value.days.map(\.date)
        var summaries: [DaySummary] = []
        var cause = trackSet.cacheCause
        var fromCache = trackSet.origin == .cache
        if let first = dates.min(), let last = dates.max() {
            for (start, end) in DayRangeWindows.windows(from: first, to: last) {
                do {
                    let value = try await history.days(from: start, to: end)
                    summaries += value.value
                    if value.origin == .cache {
                        fromCache = true
                        cause = cause ?? value.cacheCause
                    }
                } catch {
                    // A missing window would make partial records: keep what is shown, or fail.
                    if phase != .ready { phase = .failed }
                    return
                }
            }
        }
        let circles = (try? await history.clipCircles()) ?? []
        let zoneCircles = (try? await zones?.zones().map(\.circle)) ?? []
        var seen = Set<ZoneCircle>()
        clipCircles = (zoneCircles + circles).filter { seen.insert($0).inserted }
        tracks = Dictionary(trackSet.value.days.map { ($0.date, $0) }, uniquingKeysWith: { _, last in last })
        days = summaries
        origin = fromCache ? .cache : .hub
        cacheCause = fromCache ? (cause ?? .unreachable) : nil
        fetchedAt = trackSet.fetchedAt
        phase = .ready
    }
}
