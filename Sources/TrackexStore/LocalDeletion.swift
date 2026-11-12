import Foundation
import GRDB
import TrackexCore

/// Local deletion by day or area (interface 8).
extension PhoneStore {
    /// In one transaction: removes every stored point that matches the target (its local day, or
    /// inside the circle) with its marker and pending-upload row, drops batches not yet sent that are
    /// left empty, appends the hub `delete` operation to the FIFO behind every earlier operation
    /// (a batch in flight finishes first) and records the permanent tombstone with `deleted_at` now.
    /// The ticket's id is the delete operation's id.
    public func deleteLocally(_ target: DeletionTarget) async throws -> DeletionTicket {
        if case .area(let circle) = target { try validateRadius(circle.radiusMetres) }
        let nowMs = clock().storeMilliseconds
        let store = self
        return try await writer.write { db in
            try Self.deleteLocally(target, nowMs: nowMs, store: store, db)
        }
    }

    /// Every tombstone, oldest first, as targets with their `deleted_at`.
    public func tombstones() async throws -> [(target: DeletionTarget, deletedAt: Date)] {
        try await writer.read { db in
            try Tombstone.fetchAll(db).map { ($0.target, Date(storeMilliseconds: $0.deletedMs)) }
        }
    }

    private static func deleteLocally(
        _ target: DeletionTarget, nowMs: Int64, store: PhoneStore, _ db: Database
    ) throws -> DeletionTicket {
        let removed: Int
        switch target {
        case .day(let day):
            try db.execute(sql: "DELETE FROM point WHERE day = ?", arguments: [day.description])
            removed = db.changesCount
        case .area(let circle):
            let ids = try pointIDs(inside: circle, db)
            for id in ids {
                try db.execute(sql: "DELETE FROM point WHERE id = ?", arguments: [id])
            }
            removed = ids.count
        }
        try store.step(.matchingPointsDeleted)

        try db.execute(sql: """
            DELETE FROM outbox_operation
            WHERE kind = 'batch' AND state = 'queued'
              AND NOT EXISTS (SELECT 1 FROM pending_upload WHERE pending_upload.batch_id = outbox_operation.id)
            """)
        try store.step(.unsentBatchesPruned)

        let day: String?
        let circle: ZoneCircle?
        switch target {
        case .day(let d): day = d.description; circle = nil
        case .area(let c): day = nil; circle = c
        }
        try db.execute(
            sql: """
                INSERT INTO outbox_operation (kind, state, created_ms, delete_day, delete_lat, delete_lon,
                                              delete_radius_m, local_deleted)
                VALUES ('delete', 'queued', ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                nowMs, day, circle?.centre.latitude, circle?.centre.longitude, circle?.radiusMetres, removed
            ])
        let operation = db.lastInsertedRowID
        try store.step(.deleteOperationQueued)

        try db.execute(
            sql: """
                INSERT INTO tombstone (kind, day, lat, lon, radius_m, deleted_ms, operation_id)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                day == nil ? "area" : "day", day, circle?.centre.latitude, circle?.centre.longitude,
                circle?.radiusMetres, nowMs, operation
            ])
        try store.step(.tombstoneWritten)
        return DeletionTicket(id: DeletionID(rawValue: operation), target: target, localDeleted: removed)
    }

    /// Point ids inside the circle (negative gap, as `ZoneSet`), with a bounding-box prefilter.
    private static func pointIDs(inside circle: ZoneCircle, _ db: Database) throws -> [Int64] {
        let set = ZoneSet(circles: [circle])
        let latSpan = circle.radiusMetres / Contract.earthRadiusMetres * 180 / .pi * 1.01
        let cosLat = cos(circle.centre.latitude * .pi / 180)
        let lonSpan = cosLat > 0.01 ? min(180, latSpan / cosLat) : 180
        let rows = try Row.fetchAll(
            db, sql: "SELECT id, lat, lon FROM point WHERE lat BETWEEN ? AND ? AND lon BETWEEN ? AND ?",
            arguments: [
                circle.centre.latitude - latSpan, circle.centre.latitude + latSpan,
                circle.centre.longitude - lonSpan, circle.centre.longitude + lonSpan
            ])
        return rows.compactMap { row in
            set.contains(Coordinate(latitude: row["lat"], longitude: row["lon"])) ? row["id"] : nil
        }
    }
}
