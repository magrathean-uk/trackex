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
    /// The tombstone's row id: store order, which a change of the phone's clock cannot reorder.
    public var sequence: Int64

    public init(target: DeletionTarget, deletedAt: Date, confirmedAt: Date?, sequence: Int64 = 0) {
        self.sequence = sequence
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

/// A key an import undo removed (DEC-058, DEC-060), as history reads need it: the point's timestamp and
/// source, and when the hub confirmed the undo's delete.
public struct HistoryUndoneKey: Sendable, Hashable {
    public var milliseconds: Int64
    public var source: PointSource
    /// Phone time of the hub's reply to the undo's delete; nil while it is queued, in flight or quarantined.
    public var confirmedAt: Date?

    public init(milliseconds: Int64, source: PointSource, confirmedAt: Date?) {
        self.milliseconds = milliseconds
        self.source = source
        self.confirmedAt = confirmedAt
    }

    /// True unless the hub confirmed the undo before a request sent at `requestedAt`: a later reply that
    /// still holds the key holds a point another import wrote, which the hub kept.
    public func applies(toReplyRequestedAt requestedAt: Date) -> Bool {
        guard let confirmedAt else { return true }
        return confirmedAt >= requestedAt
    }
}

extension PhoneStore {
    /// The undone keys whose instant can fall on local day `day` at any offset (UTC-14 to UTC+14). Those an undo has
    /// still to remove from the store come first: a reader that finds a key twice takes the undo still at work.
    public func historyUndoneKeys(on day: LocalDay) async throws -> [HistoryUndoneKey] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let midnight = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day)) else {
            return []
        }
        let start = midnight.addingTimeInterval(-14 * 3600).storeMilliseconds
        let end = midnight.addingTimeInterval((24 + 14) * 3600).storeMilliseconds
        return try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT k.t_ms, r.source, o.state, o.acked_ms
                FROM import_run r CROSS JOIN import_run_key k ON k.import_id = r.id AND k.t_ms >= r.undo_next_ms
                LEFT JOIN outbox_operation o ON o.id = (
                    SELECT d.id FROM outbox_operation d WHERE d.delete_import = r.id AND d.delete_first_ms <= k.t_ms
                    ORDER BY d.delete_first_ms DESC LIMIT 1)
                WHERE r.undo_next_ms IS NOT NULL AND k.t_ms >= ? AND k.t_ms < ?
                UNION ALL
                SELECT k.t_ms, k.source, o.state, o.acked_ms
                FROM undone_key k LEFT JOIN outbox_operation o ON o.id = k.operation_id
                WHERE k.t_ms >= ? AND k.t_ms < ?
                """, arguments: [start, end, start, end]).compactMap { row -> HistoryUndoneKey? in
                guard let source = PointSource(rawValue: row["source"]) else { return nil }
                let state: String? = row["state"]
                let ackedMs: Int64? = row["acked_ms"]
                let confirmed = state == OutboxOperationState.acknowledged.rawValue ? ackedMs.map(Date.init(storeMilliseconds:)) : nil
                return HistoryUndoneKey(milliseconds: row["t_ms"], source: source, confirmedAt: confirmed)
            }
        }
    }

    /// Every tombstone, oldest first, with the confirmation time of its hub delete.
    public func historyTombstones() async throws -> [HistoryTombstone] {
        try await writer.read { db in try Self.historyTombstones(db) }
    }

    /// The zones, every tombstone and the rules revision, read in one transaction, so no zone or deletion written
    /// between the reads can leave them out of step (round 2 review).
    public func clipRules() async throws -> StoredClipRules {
        try await writer.read { db in
            StoredClipRules(
                circles: try GRDBZoneStore.circles(db), tombstones: try Self.historyTombstones(db),
                revision: try GRDBPointSink.rulesRevision(db).value)
        }
    }

    /// The rules revision now, read synchronously (a short read; it waits only for a write in progress).
    public func rulesRevisionNow() throws -> Int64 {
        try writer.read { db in try GRDBPointSink.rulesRevision(db).value }
    }

    /// The rules revision now and after each zone, deletion or import undo written.
    public func rulesRevisionUpdates() -> AsyncStream<Int64> {
        let observation = ValueObservation.tracking { db in try GRDBPointSink.rulesRevision(db).value }.removeDuplicates()
        let writer = self.writer
        return AsyncStream { continuation in
            let task = Task {
                do {
                    for try await value in observation.values(in: writer) { continuation.yield(value) }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func historyTombstones(_ db: Database) throws -> [HistoryTombstone] {
        try Row.fetchAll(db, sql: """
                SELECT tombstone.id, tombstone.kind, tombstone.day, tombstone.lat, tombstone.lon, tombstone.radius_m,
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
                    target: target, deletedAt: Date(storeMilliseconds: row["deleted_ms"]), confirmedAt: confirmed,
                    sequence: row["id"])
            }
    }
}

/// `PhoneStore.clipRules`: what one read transaction saw.
public struct StoredClipRules: Sendable {
    public let circles: [ZoneCircle]
    public let tombstones: [HistoryTombstone]
    public let revision: Int64
}
