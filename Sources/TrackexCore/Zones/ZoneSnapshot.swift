import Foundation

/// The zone list kept outside the app's container (DEC-055, DEC-061): one record per zone id ever saved on any
/// phone sharing the synchronisable Keychain item, each with its own version, modified time and a `deleted`
/// tombstone. Two snapshots merge per zone (`ZoneSnapshotMerge`), so two phones and a Keychain sync converge on
/// the next write. Never logged or exported: it holds zone centres.
public struct ZoneSnapshot: Sendable, Hashable, Codable {
    /// The stored layout; an item in any other layout counts as unreadable.
    public static let format = 2

    public var format: Int
    /// Sorted by id, one record per id.
    public var records: [ZoneRecord]

    enum CodingKeys: String, CodingKey {
        case format
        case records = "zones"
    }

    public static let empty = ZoneSnapshot(records: [])

    public init(records: [ZoneRecord]) {
        format = Self.format
        self.records = ZoneSnapshotMerge.union([], records)
    }

    /// The live zones (records not deleted).
    public var zones: [Zone] { records.compactMap(\.zone) }

    /// The highest version of any record; 0 for an empty snapshot.
    public var maxVersion: Int { records.map(\.version).max() ?? 0 }

    public var isEmpty: Bool { records.isEmpty }

    public func record(_ id: UUID) -> ZoneRecord? { records.first { $0.id == id } }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// Throws `ZoneSnapshotError.unreadable` for any item that is not a whole, valid snapshot in this layout.
    public static func decode(_ data: Data) throws -> ZoneSnapshot {
        guard let decoded = try? JSONDecoder().decode(ZoneSnapshot.self, from: data), decoded.format == format,
              decoded.records.allSatisfy(\.isValid)
        else { throw ZoneSnapshotError.unreadable }
        return ZoneSnapshot(records: decoded.records)
    }
}

public enum ZoneSnapshotError: Error, Sendable, Hashable {
    /// The kept item exists but is not a readable snapshot; it is never overwritten automatically.
    case unreadable
}

/// One zone id: its newest edit (name, centre, radius) or its deletion. A tombstone keeps only id, version and time.
public struct ZoneRecord: Sendable, Hashable, Codable {
    public var id: UUID
    /// Raised on every edit of this zone, including its deletion; at least 1.
    public var version: Int
    /// When this version was made, milliseconds since 1970.
    public var modifiedMs: Int64
    public var deleted: Bool
    public var name: String?
    public var lat: Double?
    public var lon: Double?
    public var radiusM: Double?

    enum CodingKeys: String, CodingKey {
        case id, version, deleted, name, lat, lon
        case modifiedMs = "modified_ms"
        case radiusM = "radius_m"
    }

    public init(zone: Zone, version: Int, modifiedMs: Int64) {
        id = zone.id
        self.version = version
        self.modifiedMs = modifiedMs
        deleted = false
        name = zone.name
        lat = zone.circle.centre.latitude
        lon = zone.circle.centre.longitude
        radiusM = zone.circle.radiusMetres
    }

    public static func tombstone(id: UUID, version: Int, modifiedMs: Int64) -> ZoneRecord {
        ZoneRecord(id: id, version: version, modifiedMs: modifiedMs, deleted: true, name: nil, lat: nil, lon: nil, radiusM: nil)
    }

    init(
        id: UUID, version: Int, modifiedMs: Int64, deleted: Bool, name: String?, lat: Double?, lon: Double?,
        radiusM: Double?
    ) {
        self.id = id
        self.version = version
        self.modifiedMs = modifiedMs
        self.deleted = deleted
        self.name = name
        self.lat = lat
        self.lon = lon
        self.radiusM = radiusM
    }

    /// The zone, nil for a tombstone.
    public var zone: Zone? {
        guard !deleted, let name, let lat, let lon, let radiusM else { return nil }
        return Zone(id: id, name: name, circle: ZoneCircle(centre: Coordinate(latitude: lat, longitude: lon), radiusMetres: radiusM))
    }

    var isValid: Bool {
        guard version >= 1 else { return false }
        if deleted { return name == nil && lat == nil && lon == nil && radiusM == nil }
        guard let lat, let lon, let radiusM, name != nil else { return false }
        return lat.isFinite && lon.isFinite && (-90...90).contains(lat) && (-180...180).contains(lon)
            && Contract.circleRadiusRange.contains(radiusM)
    }
}

/// Where the snapshot is kept outside the app's container (the synchronisable Keychain item on the phone).
public protocol ZoneSnapshotVault: Sendable {
    /// Nil when no snapshot was ever written; throws `ZoneSnapshotError.unreadable` for a damaged item and any
    /// other error when the item could not be read at all.
    func load() throws -> ZoneSnapshot?
    func save(_ snapshot: ZoneSnapshot) throws
    /// Writes `snapshot` only while the item is still unreadable and returns true; returns false and writes
    /// nothing when it became readable (or was removed) since, so a record that arrived meanwhile is never lost.
    func replaceUnreadable(with snapshot: ZoneSnapshot) throws -> Bool
}

extension ZoneSnapshotVault {
    /// Reads the item again just before the write. A vault that can compare and swap in one step overrides it.
    public func replaceUnreadable(with snapshot: ZoneSnapshot) throws -> Bool {
        do {
            _ = try load()
            return false
        } catch ZoneSnapshotError.unreadable {
            try save(snapshot)
            return true
        }
    }
}
