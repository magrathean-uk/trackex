import Foundation
import GRDB
import TrackexCore

/// A permanent tombstone as history reads need it (interface 8): the target, its `deleted_at`, and
/// when the hub confirmed the matching delete operation with `{"deleted": n}`.
public struct HistoryTombstone: Sendable, Hashable {
    public var target: DeletionTarget
    public var deletedAt: Date
    /// Phone time of the hub's `{"deleted": n}` reply; nil while the delete is queued, in flight or
    /// quarantined. A history request sent after this instant already reflects the deletion.
    public var confirmedAt: Date?

    public init(target: DeletionTarget, deletedAt: Date, confirmedAt: Date?) {
        self.target = target
        self.deletedAt = deletedAt
        self.confirmedAt = confirmedAt
    }

    /// The point matches the target (its local day, or inside the circle) and is older than `deleted_at`;
    /// the same rule `PointSink` uses to drop late points.
    public func covers(_ point: Point) -> Bool {
        Tombstone(target: target, deletedMs: deletedAt.storeMilliseconds).covers(point)
    }

    /// True unless the hub confirmed the deletion before a request sent at `requestedAt`.
    public func applies(toReplyRequestedAt requestedAt: Date) -> Bool {
        guard let confirmedAt else { return true }
        return confirmedAt >= requestedAt
    }
}

extension PhoneStore {
    /// Every tombstone, oldest first, with the confirmation time of its hub delete.
    public func historyTombstones() async throws -> [HistoryTombstone] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT tombstone.kind, tombstone.day, tombstone.lat, tombstone.lon, tombstone.radius_m,
                       tombstone.deleted_ms, outbox_operation.state, outbox_operation.acked_ms
                FROM tombstone LEFT JOIN outbox_operation ON outbox_operation.id = tombstone.operation_id
                ORDER BY tombstone.id
                """).compactMap { row -> HistoryTombstone? in
                let kind: String = row["kind"]
                let target: DeletionTarget
                if kind == "day" {
                    let text: String = row["day"]
                    guard let day = LocalDay(text) else { return nil }
                    target = .day(day)
                } else {
                    target = .area(ZoneCircle(
                        centre: Coordinate(latitude: row["lat"], longitude: row["lon"]), radiusMetres: row["radius_m"]))
                }
                let state: String? = row["state"]
                let ackedMs: Int64? = row["acked_ms"]
                let confirmed = state == OutboxOperationState.acknowledged.rawValue ? ackedMs.map(Date.init(storeMilliseconds:)) : nil
                return HistoryTombstone(
                    target: target, deletedAt: Date(storeMilliseconds: row["deleted_ms"]), confirmedAt: confirmed)
            }
        }
    }
}
