import Foundation
import GRDB
import Synchronization
import TrackexCore

/// A new zone, or a merged snapshot, was refused: at most this many are kept. The watch context and the exported
/// zones file carry no more, so one zone too many would stop every message to the watch.
public struct ZoneLimitReached: Error, Equatable {
    public static let maximum = 100

    public init() {}
}

/// The `ZoneStoring` implementation over `PhoneStore`: the zone table read by `PointSink` and the
/// watch context publisher. Every save and remove raises that zone's version and a removal leaves a tombstone
/// (`zone_tombstone`), so the Keychain snapshot (`ZoneBackup`) merges per zone (DEC-055, DEC-061). With the backup
/// attached (`PhoneStore.zoneEditHook`) the edit goes through it, one at a time: Keychain first, then a short local
/// transaction (DEC-062).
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
        guard zone.circle.staysWithinMapLatitudes else { throw StoreError.zoneBeyondMapLatitudes }
        try await edit(ZoneRecord(zone: zone, version: 0, modifiedMs: store.clock().storeMilliseconds))
    }

    public func remove(id: UUID) async throws {
        try await edit(.tombstone(id: id, version: 0, modifiedMs: store.clock().storeMilliseconds))
    }

    /// One edit; its `version` is set here, one above every copy of that zone this phone can see.
    func edit(_ change: ZoneRecord) async throws {
        if try await store.zoneEditHook.run(change) { return }
        try await store.writer.write { db in
            var record = change
            record.version = try Self.version(of: change.id, db) + 1
            try Self.keepingLimit(db) { try Self.upsert(record, db) }
            try ZoneCoverage.scrub(db)
            if let circle = record.zone?.circle { try ZoneCoverage.withdrawUploads(inside: [circle], db) }
        }
    }

    /// Runs a zone write inside its transaction and throws `ZoneLimitReached`, rolling it back, when it leaves more
    /// active zones than the limit and more than before. A store already over it can still be edited and reduced.
    private static func keepingLimit<T>(_ db: Database, _ write: () throws -> T) throws -> T {
        let before = try fetchZones(db).count
        let result = try write()
        let after = try fetchZones(db).count
        guard after <= ZoneLimitReached.maximum || after <= before else { throw ZoneLimitReached() }
        return result
    }

    /// Every zone record, live and tombstoned. Synchronous: the backup reads it before anything else reads the zones.
    public func snapshot() throws -> ZoneSnapshot {
        try store.writer.read { db in try Self.snapshot(db) }
    }

    /// Applies a merged snapshot in one short transaction (DEC-061): every record that wins over the local one
    /// replaces it; `updates()` then emits the new list. Refuses the whole snapshot when a live record is out of
    /// range or the result would pass the zone limit (`ZoneLimitReached`). Returns the circles of zones that became
    /// live or moved. `settle` keeps an adoption in the same transaction (`PhoneStore.markZonesAdopted`), so a
    /// relaunch finds the zones settled.
    @discardableResult
    public func apply(_ snapshot: ZoneSnapshot, settle: Bool = false) throws -> [ZoneCircle] {
        for zone in snapshot.zones { try validateRadius(zone.circle.radiusMetres) }
        return try store.writer.write { db in
            let added = try Self.keepingLimit(db) { try Self.apply(snapshot, db) }
            if settle { try PhoneStore.markZonesAdopted(db) }
            try store.step(.zoneRecordsApplied)
            return added
        }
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
        // Also for a snapshot that only removes zones: an anchor of a removed zone is not kept.
        try ZoneCoverage.scrub(db)
        try ZoneCoverage.withdrawUploads(inside: added, db)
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

    /// The active zones: every live zone except one centred beyond `ZoneCircle.maxZoneCentreLatitude`. Such a
    /// zone can only arrive from a backup made before the limit; it stays in the store and the snapshot (so the
    /// backup keeps it) but is applied nowhere, and `ZoneBackup.Status.inactiveZoneCount` reports it.
    static func fetchZones(_ db: Database) throws -> [Zone] {
        try Row.fetchAll(db, sql: "SELECT id, name, lat, lon, radius_m FROM zone ORDER BY name, id").compactMap { row in
            let text: String = row["id"]
            guard let id = UUID(uuidString: text) else { return nil }
            let zone = Zone(
                id: id, name: row["name"],
                circle: ZoneCircle(
                    centre: Coordinate(latitude: row["lat"], longitude: row["lon"]), radiusMetres: row["radius_m"]))
            return zone.circle.staysWithinMapLatitudes ? zone : nil
        }
    }

    static func circles(_ db: Database) throws -> [ZoneCircle] {
        try fetchZones(db).map(\.circle)
    }
}

/// How a zone edit reaches the backup (DEC-062). `ZoneBackup` installs itself here: it queues the edit behind every
/// earlier one, reads the Keychain, sets the edit's version above every copy it sees, writes the merged snapshot
/// and then applies it locally, all outside any long SQLite transaction. Held weakly; without it an edit only
/// touches the store.
public final class ZoneEditHook: Sendable {
    public typealias Body = @Sendable (ZoneRecord) async throws -> Bool
    private let body = Mutex<Body?>(nil)

    public init() {}

    public func install(_ body: Body?) { self.body.withLock { $0 = body } }

    /// True when the backup made the edit.
    func run(_ change: ZoneRecord) async throws -> Bool {
        guard let body = body.withLock({ $0 }) else { return false }
        return try await body(change)
    }
}
