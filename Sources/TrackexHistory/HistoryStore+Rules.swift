import Foundation
import TrackexCore
import TrackexStore

extension HistoryStore {
    /// Zones, deleted areas and the rules revision from one store transaction.
    public func clipRules() async throws -> ClipRules {
        let read = try await store.clipRules()
        return ClipRules(circles: read.circles, purgedAreas: Self.areas(read.tombstones), revision: read.revision)
    }

    public nonisolated func clipRuleChanges() -> AsyncStream<Int64> { store.rulesRevisionUpdates() }

    public nonisolated func rulesRevisionNow() -> Int64? { try? store.rulesRevisionNow() }

    static func areas(_ tombstones: [HistoryTombstone]) -> [PurgedArea] {
        TombstoneScrub.standing(tombstones).compactMap { tombstone in
            guard case let .area(circle) = tombstone.target else { return nil }
            return PurgedArea(circle: circle, deletedAt: tombstone.deletedAt, confirmedAt: tombstone.confirmedAt)
        }
    }
}
