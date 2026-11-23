import Foundation
import Security
import Testing
import TrackexCore
@testable import TrackexHubClient

/// The zone snapshot's Keychain item (DEC-055) and the bearer item it must not change.
@Suite struct KeychainZoneVaultTests {
    @Test func theBearerItemStaysThisDeviceOnlyAndUnsynchronised() {
        let bearer = KeychainStore()
        #expect(!bearer.synchronizable && bearer.service == "com.magrathean.trackex.hub")
        #expect(bearer.protection[kSecAttrAccessible as String] as? String
            == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        #expect((bearer.protection[kSecAttrSynchronizable as String] as? Bool) == false)
    }

    @Test func theZoneItemIsSynchronisableAndReadableAfterFirstUnlock() {
        let zones = KeychainStore(service: KeychainZoneVault.service, synchronizable: true)
        #expect(KeychainZoneVault.service == "eu.bolyki.trackex.zones")
        #expect(zones.protection[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlock as String)
        #expect((zones.protection[kSecAttrSynchronizable as String] as? Bool) == true)
    }

    @Test func snapshotRoundTripsThroughTheItem() throws {
        let items = InMemorySecureItemStore()
        let vault = KeychainZoneVault(items: items)
        #expect(try vault.load() == nil)
        let snapshot = ZoneSnapshot(records: [ZoneRecord(zone: Zone(id: UUID(), name: "Z", circle: ZoneCircle(
            centre: Coordinate(latitude: 10, longitude: -30), radiusMetres: 100)), version: 3, modifiedMs: 1)])
        try vault.save(snapshot)
        #expect(try vault.load() == snapshot)
        try items.save(Data("not json".utf8), account: KeychainZoneVault.account)
        #expect(throws: ZoneSnapshotError.unreadable) { try vault.load() }
    }
}
