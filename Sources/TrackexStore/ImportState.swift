import Foundation
import GRDB
import TrackexCore

/// Health route anchor and imported route UUIDs, kept for TrackexImport.
extension PhoneStore {
    /// The archived `HKQueryAnchor` of the workout route query; nil before the first import.
    public func healthAnchor() async throws -> Data? {
        try await writer.read { db in try Data.fetchOne(db, sql: "SELECT anchor FROM health_anchor WHERE id = 1") }
    }

    public func setHealthAnchor(_ anchor: Data) async throws {
        try await writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO health_anchor (id, anchor) VALUES (1, ?)
                    ON CONFLICT (id) DO UPDATE SET anchor = excluded.anchor
                    """,
                arguments: [anchor])
        }
    }

    public func isRouteImported(_ uuid: UUID) async throws -> Bool {
        try await writer.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM imported_route WHERE uuid = ?)", arguments: [uuid.uuidString])
                ?? false
        }
    }

    /// Records a route as imported; a repeat keeps the first record.
    public func markRouteImported(_ uuid: UUID, source: PointSource) async throws {
        let nowMs = clock().storeMilliseconds
        try await writer.write { db in
            try db.execute(
                sql: "INSERT INTO imported_route (uuid, source, imported_ms) VALUES (?, ?, ?) ON CONFLICT (uuid) DO NOTHING",
                arguments: [uuid.uuidString, source.rawValue, nowMs])
        }
    }
}
