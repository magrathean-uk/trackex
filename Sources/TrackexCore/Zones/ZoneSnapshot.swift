import Foundation

/// The whole zone list at one revision (DEC-055): what the phone keeps in its synchronisable Keychain item
/// so a reinstall, or a new phone on the same iCloud Keychain, gets its zones back before anything is
/// recorded or imported. A deleted zone is simply absent, and the revision stops an older snapshot from
/// overwriting a newer list. Never logged or exported: it holds zone centres.
public struct ZoneSnapshot: Sendable, Hashable, Codable {
    /// Raised by every save and remove in the phone store; 0 means the store never held a zone.
    public var revision: Int
    public var entries: [ZoneSnapshotEntry]

    enum CodingKeys: String, CodingKey {
        case revision
        case entries = "zones"
    }

    public init(revision: Int, zones: [Zone]) {
        self.revision = revision
        entries = zones.map(ZoneSnapshotEntry.init)
    }

    public var zones: [Zone] { entries.map(\.zone) }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> ZoneSnapshot {
        let snapshot = try JSONDecoder().decode(ZoneSnapshot.self, from: data)
        guard snapshot.revision >= 0 else { throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "revision")) }
        return snapshot
    }
}

/// One stored zone: id, name, centre and radius.
public struct ZoneSnapshotEntry: Sendable, Hashable, Codable {
    public var id: UUID
    public var name: String
    public var lat: Double
    public var lon: Double
    public var radiusM: Double

    enum CodingKeys: String, CodingKey {
        case id, name, lat, lon
        case radiusM = "radius_m"
    }

    public init(_ zone: Zone) {
        id = zone.id
        name = zone.name
        lat = zone.circle.centre.latitude
        lon = zone.circle.centre.longitude
        radiusM = zone.circle.radiusMetres
    }

    public var zone: Zone {
        Zone(id: id, name: name, circle: ZoneCircle(centre: Coordinate(latitude: lat, longitude: lon), radiusMetres: radiusM))
    }
}

/// Where the snapshot is kept outside the app's container (the synchronisable Keychain item on the phone).
public protocol ZoneSnapshotVault: Sendable {
    /// Nil when no snapshot was ever written.
    func load() throws -> ZoneSnapshot?
    func save(_ snapshot: ZoneSnapshot) throws
}
