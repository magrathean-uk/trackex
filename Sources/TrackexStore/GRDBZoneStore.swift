import Foundation
import GRDB
import Synchronization
import TrackexCore

/// The `ZoneStoring` implementation over `PhoneStore`: the zone table read by `PointSink` and the
/// watch context publisher. Every save and remove raises that zone's version in the same transaction and a
/// removal leaves a tombstone (`zone_tombstone`), so the Keychain snapshot (`ZoneBackup`) merges per zone
/// (DEC-055, DEC-061). Before the transaction commits, `PhoneStore.zoneEditHook` gets the new local snapshot.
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
        let nowMs = store.clock().storeMilliseconds
        let hook = store.zoneEditHook
        try await store.writer.write { db in
            let version = try Self.version(of: zone.id, db) + 1
            try Self.upsert(ZoneRecord(zone: zone, version: version, modifiedMs: nowMs), db)
            try hook.run(db)
        }
    }

    public func remove(id: UUID) async throws {
        let nowMs = store.clock().storeMilliseconds
        let hook = store.zoneEditHook
        try await store.writer.write { db in
            let version = try Self.version(of: id, db) + 1
            try Self.upsert(.tombstone(id: id, version: version, modifiedMs: nowMs), db)
            try hook.run(db)
        }
    }

    /// Every zone record, live and tombstoned. Synchronous: the backup reads it before anything else reads the zones.
    public func snapshot() throws -> ZoneSnapshot {
        try store.writer.read { db in try Self.snapshot(db) }
    }

    /// Applies a merged snapshot in one transaction (DEC-061): every record that wins over the local one replaces
    /// it; `updates()` then emits the new list. Refuses the whole snapshot when a live record is out of range.
    /// Returns the circles of zones that became live or moved.
    @discardableResult
    public func apply(_ snapshot: ZoneSnapshot, discardingUnsentPointsInside discard: Bool = false) throws -> [ZoneCircle] {
        try exclusively { try $0.apply(snapshot, discardingUnsentPointsInside: discard) }
    }

    /// One write transaction over the zone records, for the backup's read, merge and write (DEC-061): edits wait
    /// until it ends, so an edit's own Keychain write is never overwritten by an older merge. A thrown error rolls
    /// everything back.
    public func exclusively<T>(_ body: (ZoneRecordsTransaction) throws -> T) throws -> T {
        try store.writer.write { db in try body(ZoneRecordsTransaction(db: db)) }
    }

    static func apply(_ snapshot: ZoneSnapshot, _ db: Database) throws -> [ZoneCircle] {
        let local = try Self.snapshot(db)
        var added: [ZoneCircle] = []
        for record in snapshot.records {
            let mine = local.record(record.id)
            if let mine, !ZoneSnapshotMerge.wins(record, over: mine) { continue }
            if let zone = record.zone, mine?.zone?.circle != zone.circle { added.append(zone.circle) }
            try upsert(record, db)
        }
        return added
    }

    static func snapshot(_ db: Database) throws -> ZoneSnapshot {
        var records: [ZoneRecord] = try Row.fetchAll(
            db, sql: "SELECT id, name, lat, lon, radius_m, version, modified_ms FROM zone"
        ).compactMap { row in
            let text: String = row["id"]
            guard let id = UUID(uuidString: text) else { return nil }
            let zone = Zone(
                id: id, name: row["name"],
                circle: ZoneCircle(centre: Coordinate(latitude: row["lat"], longitude: row["lon"]), radiusMetres: row["radius_m"]))
            return ZoneRecord(zone: zone, version: row["version"], modifiedMs: row["modified_ms"])
        }
        records += try Row.fetchAll(db, sql: "SELECT id, version, modified_ms FROM zone_tombstone").compactMap { row in
            let text: String = row["id"]
            guard let id = UUID(uuidString: text) else { return nil }
            return ZoneRecord.tombstone(id: id, version: row["version"], modifiedMs: row["modified_ms"])
        }
        return ZoneSnapshot(records: records)
    }

    static func version(of id: UUID, _ db: Database) throws -> Int {
        let live = try Int.fetchOne(db, sql: "SELECT version FROM zone WHERE id = ?", arguments: [id.uuidString]) ?? 0
        let gone = try Int.fetchOne(db, sql: "SELECT version FROM zone_tombstone WHERE id = ?", arguments: [id.uuidString]) ?? 0
        return max(live, gone)
    }

    static func upsert(_ record: ZoneRecord, _ db: Database) throws {
        if let zone = record.zone {
            try db.execute(sql: "DELETE FROM zone_tombstone WHERE id = ?", arguments: [zone.id.uuidString])
            try db.execute(
                sql: """
                    INSERT INTO zone (id, name, lat, lon, radius_m, version, modified_ms) VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (id) DO UPDATE SET name = excluded.name, lat = excluded.lat,
                        lon = excluded.lon, radius_m = excluded.radius_m, version = excluded.version,
                        modified_ms = excluded.modified_ms
                    """,
                arguments: [
                    zone.id.uuidString, zone.name, zone.circle.centre.latitude, zone.circle.centre.longitude,
                    zone.circle.radiusMetres, record.version, record.modifiedMs
                ])
        } else {
            try db.execute(sql: "DELETE FROM zone WHERE id = ?", arguments: [record.id.uuidString])
            try db.execute(
                sql: """
                    INSERT INTO zone_tombstone (id, version, modified_ms) VALUES (?, ?, ?)
                    ON CONFLICT (id) DO UPDATE SET version = excluded.version, modified_ms = excluded.modified_ms
                    """,
                arguments: [record.id.uuidString, record.version, record.modifiedMs])
        }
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

/// The zone records inside `GRDBZoneStore.exclusively`.
public struct ZoneRecordsTransaction {
    let db: Database

    public func snapshot() throws -> ZoneSnapshot { try GRDBZoneStore.snapshot(db) }

    /// Applies the winning records; with `discard`, points recorded inside zones that became live and never sent
    /// are removed in the same transaction (a late adoption, before uploads resume).
    @discardableResult
    public func apply(_ snapshot: ZoneSnapshot, discardingUnsentPointsInside discard: Bool) throws -> [ZoneCircle] {
        for zone in snapshot.zones { try validateRadius(zone.circle.radiusMetres) }
        let added = try GRDBZoneStore.apply(snapshot, db)
        if discard, !added.isEmpty { try PhoneStore.discardUnsentPoints(inside: added, db) }
        return added
    }
}

/// What runs inside a zone edit's transaction before it commits. `ZoneBackup` installs itself here: it reads
/// the Keychain snapshot, merges it with the new local records, writes the result and hands back the merged
/// snapshot, which the same transaction applies locally. The hook never fails the edit.
public final class ZoneEditHook: Sendable {
    public typealias Body = @Sendable (ZoneSnapshot) -> ZoneSnapshot?
    private let body = Mutex<Body?>(nil)

    public init() {}

    public func install(_ body: Body?) { self.body.withLock { $0 = body } }

    func run(_ db: Database) throws {
        guard let body = body.withLock({ $0 }) else { return }
        let local = try GRDBZoneStore.snapshot(db)
        guard let merged = body(local), merged != local else { return }
        for zone in merged.zones { try validateRadius(zone.circle.radiusMetres) }
        _ = try GRDBZoneStore.apply(merged, db)
    }
}
