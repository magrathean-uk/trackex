import Foundation
import TrackexCore

/// The zone snapshot (DEC-055) in its own synchronisable Keychain item, service `eu.bolyki.trackex.zones`.
/// The hub never receives it (A5).
public struct KeychainZoneVault: ZoneSnapshotVault {
    public static let service = "eu.bolyki.trackex.zones"
    public static let account = "zones"

    let items: any SecureItemStore

    public init(items: any SecureItemStore = KeychainStore(service: KeychainZoneVault.service, synchronizable: true)) {
        self.items = items
    }

    public func load() throws -> ZoneSnapshot? {
        guard let data = try items.load(account: Self.account) else { return nil }
        return try ZoneSnapshot.decode(data)
    }

    public func save(_ snapshot: ZoneSnapshot) throws {
        try items.save(snapshot.encoded(), account: Self.account)
    }

    public func delete() throws {
        try items.delete(account: Self.account)
    }
}
