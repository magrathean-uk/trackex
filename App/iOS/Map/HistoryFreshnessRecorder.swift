import Foundation
import Observation
import TrackexCore
import TrackexUI

/// The origin and fetch time of the last track set the map read, for the status dot and the Sync sheet.
@MainActor @Observable
final class HistoryFreshnessBox {
    var value: HistoryFreshness?
}

/// Forwards every call to the history reader and records the origin and fetch time of each track set
/// before returning it, so the dot and the Sync sheet see exactly what the map draws.
struct HistoryFreshnessRecorder: HistoryReading {
    let base: any HistoryReading
    let box: HistoryFreshnessBox

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        try await base.days(from: start, to: end)
    }

    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> {
        try await base.day(date)
    }

    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        let value = try await base.tracks(period: period, level: level)
        let freshness = HistoryFreshness(origin: value.origin, fetchedAt: value.fetchedAt, cause: value.cacheCause)
        await MainActor.run { box.value = freshness }
        return value
    }

    func clipCircles() async throws -> [ZoneCircle] {
        try await base.clipCircles()
    }

    func invalidate(after target: DeletionTarget) async {
        await base.invalidate(after: target)
    }
}
