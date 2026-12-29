import Foundation
import Synchronization
import TrackexCore
import TrackexStore

extension HistoryStore {
    /// The deletions and import undos to apply to pages of `key` whose oldest request was sent at `since`.
    func scrub(for key: CacheKey, readSince since: Date) async throws -> TombstoneScrub {
        let tombstones = try await store.historyTombstones()
        if case let .day(day) = key {
            return TombstoneScrub(tombstones: tombstones, undone: try await store.historyUndoneKeys(on: day))
        }
        return TombstoneScrub(tombstones: tombstones, undoneDays: try await store.historyUndoneDays(confirmedSince: since))
    }

    /// Takes everything deleted on this phone out of the saved replies, in the files a deletion can have touched. A
    /// read scrubs only its own query, and a deleted day is not listed any more, so its files would never be read
    /// again. Runs at launch and after every change of the store's rules (`DeletionFollower`), whichever screen made
    /// the deletion; a run cut short is made up for by the next.
    func scrubSavedReplies() async {
        guard !stopped else { return }
        // An unfinished drop of every saved reply is tried again here, at launch and after every deletion.
        if cache.isDoubtful { cache.removeAll() }
        var mark = cache.scrubMark()
        guard let tombstones = try? await store.historyTombstones(),
              let undone = try? await store.historyUndoneDays(confirmedSince: .distantPast, after: mark.lastUndo)
        else {
            savedScrubDue = true
            return
        }
        let deletedMs = { (tombstone: HistoryTombstone) in Int64((tombstone.deletedAt.timeIntervalSince1970 * 1000).rounded()) }
        let fresh = tombstones.filter { mark.deletions[$0.sequence] != deletedMs($0) }
        savedScrubDue = false
        guard !fresh.isEmpty || !undone.isEmpty else { return }
        savedScrubs += 1
        guard await scrubFiles(fresh: fresh, tombstones: tombstones, undone: undone) else {
            savedScrubDue = true
            return
        }
        guard !stopped else { return }
        mark.deletions = Dictionary(tombstones.map { ($0.sequence, deletedMs($0)) }, uniquingKeysWith: max)
        mark.lastUndo = max(mark.lastUndo, undone.map(\.operation).max() ?? 0)
        if !cache.saveScrubMark(mark) { savedScrubDue = true }
    }

    /// Scrubs every saved file the `fresh` deletions and the `undone` days can have touched. True only when each is
    /// then clean or gone, so the mark may advance.
    private func scrubFiles(
        fresh: [HistoryTombstone], tombstones: [HistoryTombstone], undone: [HistoryUndoneDay]
    ) async -> Bool {
        guard let saved = try? cache.listedKeys() else { return false }
        let undoneDays = Set(undone.map(\.day))
        var clean = true
        // One snapshot and one cut-off per deletion for every file.
        let base = TombstoneScrub(tombstones: tombstones, undoneDays: undone)
        let reach = fresh.map { tombstone in
            (target: tombstone.target, lastDay: TombstoneScrub.latestDay(of: tombstone.deletedAt))
        }
        for key in saved where reach.contains(where: { key.canHold($0.target, upTo: $0.lastDay) })
            || undoneDays.contains(where: { key.isAffected(by: .day($0)) }) {
            var keys: [HistoryUndoneKey] = []
            if case let .day(day) = key, undoneDays.contains(day) {
                guard let read = try? await store.historyUndoneKeys(on: day) else { return false }
                keys = read
            }
            guard !stopped else { return false }
            if !rewrite(key, with: base.withUndone(keys)) { clean = false }
            // Many files can hold a deleted area; reads the screen waits for go in between.
            await Task.yield()
        }
        return clean
    }

    private func rewrite(_ key: CacheKey, with scrub: TombstoneScrub) -> Bool {
        switch key {
        case .days: cache.rewrite(key, as: DaySummaryRecord.self) { $0.map(scrub.days) }
        case .day: cache.rewrite(key, as: Point.self, scrub: scrub.detail)
        case .tracks: cache.rewrite(key, as: DayTrackRecord.self) { $0.map(scrub.tracks) }
        }
    }
}

extension CacheKey {
    /// Whether a saved reply to this query can hold something the deletion of `target` removed: any day for an area,
    /// up to `lastDay`, the last one the deletion can reach.
    func canHold(_ target: DeletionTarget, upTo lastDay: LocalDay) -> Bool {
        guard isAffected(by: target) else { return false }
        guard case .area = target, let oneDay else { return true }
        return oneDay <= lastDay
    }
}

/// Holds the task that follows the deletions of one `HistoryStore` and ends it with the store.
final class DeletionFollower: Sendable {
    private let task = Mutex<Task<Void, Never>?>(nil)

    func follow(_ following: Task<Void, Never>) { task.withLock { $0 = following } }

    func stop() { task.withLock { $0?.cancel() } }

    deinit { stop() }
}
