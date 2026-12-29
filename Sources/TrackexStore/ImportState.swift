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

    /// Which of these routes are recorded as imported, in one read. Each is a bound value, so the caller keeps a
    /// call to a few hundred.
    public func importedRoutes(among uuids: [UUID]) async throws -> Set<UUID> {
        guard !uuids.isEmpty else { return [] }
        return try await writer.read { db in
            let marks = databaseQuestionMarks(count: uuids.count)
            let known = try String.fetchCursor(
                db, sql: "SELECT uuid FROM imported_route WHERE uuid IN (\(marks))",
                arguments: StatementArguments(uuids.map(\.uuidString)))
            var imported: Set<UUID> = []
            while let text = try known.next() {
                if let uuid = UUID(uuidString: text) { imported.insert(uuid) }
            }
            return imported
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

    /// Takes over an anchor and a route list that were kept elsewhere, in one transaction. What is stored here
    /// already is newer and stays.
    public func adoptHealthState(anchor: Data?, routes: [UUID]) async throws {
        let nowMs = clock().storeMilliseconds
        try await writer.write { db in
            if let anchor {
                try db.execute(
                    sql: "INSERT INTO health_anchor (id, anchor) VALUES (1, ?) ON CONFLICT (id) DO NOTHING", arguments: [anchor])
            }
            let insert = try db.cachedStatement(sql: """
                INSERT INTO imported_route (uuid, source, imported_ms) VALUES (?, 'health', ?) ON CONFLICT (uuid) DO NOTHING
                """)
            for route in routes { try insert.execute(arguments: [route.uuidString, nowMs]) }
        }
    }
}

/// The same record through the store's sink, which is what the app hands to imports.
extension GRDBPointSink {
    public func healthAnchor() async throws -> Data? { try await store.healthAnchor() }

    public func setHealthAnchor(_ anchor: Data) async throws { try await store.setHealthAnchor(anchor) }

    public func isRouteImported(_ uuid: UUID) async throws -> Bool { try await store.isRouteImported(uuid) }

    public func importedRoutes(among uuids: [UUID]) async throws -> Set<UUID> {
        try await store.importedRoutes(among: uuids)
    }

    public func markRouteImported(_ uuid: UUID, source: PointSource) async throws {
        try await store.markRouteImported(uuid, source: source)
    }

    public func adoptHealthState(anchor: Data?, routes: [UUID]) async throws {
        try await store.adoptHealthState(anchor: anchor, routes: routes)
    }
}
