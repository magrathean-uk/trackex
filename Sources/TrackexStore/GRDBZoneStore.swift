import Foundation
import GRDB
import TrackexCore

/// The `ZoneStoring` implementation over `PhoneStore`: the zone table read by `PointSink` and the
/// watch context publisher. Every save and remove raises the zone revision (`zone_meta`) in the same
/// transaction, so the Keychain snapshot (`ZoneBackup`) can tell a newer list from an older one (DEC-055).
public struct GRDBZoneStore: ZoneStoring {
    let store: PhoneStore

    public init(store: PhoneStore) {
        self.store = store
    }

    public func zones() async throws -> [Zone] {
        try await store.writer.read { db in try Self.fetchZones(db) }
    }

    public func save(_ zone: Zone) async throws {
        try validateRadius(zone.circle.radiusMetres)
        try await store.writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO zone (id, name, lat, lon, radius_m) VALUES (?, ?, ?, ?, ?)
                    ON CONFLICT (id) DO UPDATE SET name = excluded.name, lat = excluded.lat,
                        lon = excluded.lon, radius_m = excluded.radius_m
                    """,
                arguments: [
                    zone.id.uuidString, zone.name, zone.circle.centre.latitude, zone.circle.centre.longitude,
                    zone.circle.radiusMetres
                ])
            try Self.raiseRevision(db)
        }
    }

    public func remove(id: UUID) async throws {
        try await store.writer.write { db in
            try db.execute(sql: "DELETE FROM zone WHERE id = ?", arguments: [id.uuidString])
            try Self.raiseRevision(db)
        }
    }

    /// The zone list and its revision, read together. Synchronous: the launch restore runs it before anything
    /// else reads the zones.
    public func snapshot() throws -> ZoneSnapshot {
        try store.writer.read { db in
            ZoneSnapshot(revision: try Self.revision(db), zones: try Self.fetchZones(db))
        }
    }

    /// The zone revision alone.
    public func revision() throws -> Int {
        try store.writer.read { db in try Self.revision(db) }
    }

    /// Replaces every zone and the revision with `snapshot` in one transaction; `updates()` then emits the new
    /// list. Refuses the whole snapshot when any radius is out of range, so a damaged item changes nothing.
    public func replace(with snapshot: ZoneSnapshot) throws {
        let zones = snapshot.zones
        for zone in zones { try validateRadius(zone.circle.radiusMetres) }
        try store.writer.write { db in
            try db.execute(sql: "DELETE FROM zone")
            for zone in zones {
                try db.execute(
                    sql: "INSERT INTO zone (id, name, lat, lon, radius_m) VALUES (?, ?, ?, ?, ?)",
                    arguments: [
                        zone.id.uuidString, zone.name, zone.circle.centre.latitude, zone.circle.centre.longitude,
                        zone.circle.radiusMetres
                    ])
            }
            try db.execute(sql: "UPDATE zone_meta SET revision = ? WHERE id = 1", arguments: [snapshot.revision])
        }
    }

    static func revision(_ db: Database) throws -> Int {
        try Int.fetchOne(db, sql: "SELECT revision FROM zone_meta WHERE id = 1") ?? 0
    }

    static func raiseRevision(_ db: Database) throws {
        try db.execute(sql: "UPDATE zone_meta SET revision = revision + 1 WHERE id = 1")
    }

    public func updates() -> AsyncStream<[Zone]> {
        let observation = ValueObservation.tracking { db in try Self.fetchZones(db) }
        let writer = store.writer
        return AsyncStream { continuation in
            let task = Task {
                do {
                    for try await zones in observation.values(in: writer) {
                        continuation.yield(zones)
                    }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func fetchZones(_ db: Database) throws -> [Zone] {
        try Row.fetchAll(db, sql: "SELECT id, name, lat, lon, radius_m FROM zone ORDER BY name, id").compactMap { row in
            let text: String = row["id"]
            guard let id = UUID(uuidString: text) else { return nil }
            return Zone(
                id: id, name: row["name"],
                circle: ZoneCircle(
                    centre: Coordinate(latitude: row["lat"], longitude: row["lon"]), radiusMetres: row["radius_m"]))
        }
    }

    static func circles(_ db: Database) throws -> [ZoneCircle] {
        try fetchZones(db).map(\.circle)
    }
}
