import Foundation
import TrackexCore
import TrackexStore

extension HistoryStore {
    /// Every day tombstone's day with its latest sequence (store order, not `deleted_at`).
    public func dayDeletions() async throws -> [LocalDay: Int64] {
        var result: [LocalDay: Int64] = [:]
        for tombstone in try await store.historyTombstones() {
            guard case let .day(day) = tombstone.target else { continue }
            result[day] = max(result[day] ?? tombstone.sequence, tombstone.sequence)
        }
        return result
    }

    /// A summary carries no points, so an area tombstone its reply does not reflect yet (pending, or
    /// confirmed after the request) cannot be taken out of its figures. Every day such a circle can touch
    /// (any day up to the tombstone's `deleted_at`) is marked `figuresPending` instead, with no detail read;
    /// the figures return with the first reply requested after the hub confirmed the deletion. So is a day an
    /// import undo removed points from, for the same time.
    func summariesMarkedForAreas(_ entry: CacheEntry<DaySummaryRecord>) async throws -> [DaySummary] {
        let scrub = try await self.scrub(for: entry.key, readSince: entry.readSince)
        return entry.pages.flatMap { page in
            page.items.map { item in
                var summary = item.value
                summary.figuresPending = !scrub.areaClips(for: item.date, requestedAt: page.requestedAt).isEmpty
                    || !scrub.undoneSources(on: item.date, requestedAt: page.requestedAt).isEmpty
                return summary
            }
        }
    }

    /// The cached reply of `days(from:to:)`, scrubbed and marked as a served one would be; never asks the hub
    /// and never writes the cache.
    public func savedDays(from start: LocalDay, to end: LocalDay) async -> HistoryValue<[DaySummary]>? {
        guard !(await hub.managedHistoryKnown()),
              var entry: CacheEntry<DaySummaryRecord> = cache.load(.days(from: start, to: end)),
              let tombstones = try? await store.historyTombstones()
        else { return nil }
        let scrub = TombstoneScrub(tombstones: tombstones)
        entry.pages = entry.pages.map { scrub.days($0) }
        guard let summaries = try? await summariesMarkedForAreas(entry), !(await hub.managedHistoryKnown()) else { return nil }
        return HistoryValue(value: summaries, origin: .cache, fetchedAt: entry.fetchedAt)
    }
}
