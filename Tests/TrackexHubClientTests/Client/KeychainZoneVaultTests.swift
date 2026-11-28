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

    private static func record(_ name: String, version: Int = 1) -> ZoneRecord {
        ZoneRecord(zone: Zone(id: UUID(), name: name, circle: ZoneCircle(
            centre: Coordinate(latitude: 10, longitude: -30), radiusMetres: 100)), version: version, modifiedMs: 1)
    }

    /// #94: a sync makes the damaged item readable after the vault's last read and before its write. The
    /// replacement is written beside the item, never over it, so the arrived records (a zone and a deletion)
    /// survive and every later read and save merges them with this phone's records.
    @Test func aSyncArrivingJustBeforeTheReplacementIsKeptAndMerged() throws {
        let items = SyncingItems()
        let vault = KeychainZoneVault(items: items)
        try items.save(Data("damaged".utf8), account: KeychainZoneVault.account)
        let arrived = ZoneSnapshot(records: [Self.record("Arrived"), ZoneRecord.tombstone(id: UUID(), version: 2, modifiedMs: 5)])
        let local = ZoneSnapshot(records: [Self.record("Local")])
        items.afterNextLoad(of: KeychainZoneVault.account) {
            try? items.save(arrived.encoded(), account: KeychainZoneVault.account)
        }

        #expect(try vault.replaceUnreadable(with: local))
        #expect(try items.load(account: KeychainZoneVault.account) == arrived.encoded(), "the arrived item is untouched")
        let merged = ZoneSnapshotMerge.merge(arrived, local)
        #expect(try vault.load() == merged)

        try vault.save(merged)
        #expect(try items.load(account: KeychainZoneVault.replacementAccount) == nil)
        #expect(try vault.load() == merged)
    }

    /// #94: the main item becomes readable between a read that saw only the replacement and the next save:
    /// the save merges what arrived instead of writing over it.
    @Test func aSaveMergesAMainItemThatBecameReadableAfterTheRead() throws {
        let items = SyncingItems()
        let vault = KeychainZoneVault(items: items)
        try items.save(Data("damaged".utf8), account: KeychainZoneVault.account)
        let local = ZoneSnapshot(records: [Self.record("Local")])
        #expect(try vault.replaceUnreadable(with: local))
        #expect(try vault.load() == local, "while the item stays unreadable the replacement is read")

        let arrived = ZoneSnapshot(records: [Self.record("Arrived")])
        try items.save(arrived.encoded(), account: KeychainZoneVault.account)
        try vault.save(local)
        #expect(try vault.load() == ZoneSnapshotMerge.merge(arrived, local))
        #expect(try items.load(account: KeychainZoneVault.replacementAccount) == nil)
    }

    /// #94: while the main item stays unreadable, a save merges into the replacement another phone wrote meanwhile.
    @Test func aSaveWhileUnreadableMergesAnotherPhonesReplacement() throws {
        let items = SyncingItems()
        let vault = KeychainZoneVault(items: items)
        try items.save(Data("damaged".utf8), account: KeychainZoneVault.account)
        let local = ZoneSnapshot(records: [Self.record("Local")])
        #expect(try vault.replaceUnreadable(with: local))
        let other = ZoneSnapshot(records: [Self.record("Other phone")])
        try items.save(other.encoded(), account: KeychainZoneVault.replacementAccount)
        try vault.save(local)
        #expect(try vault.load() == ZoneSnapshotMerge.merge(other, local))
    }
}

/// `InMemorySecureItemStore` with a hook that runs once right after the next load of one account: a Keychain
/// sync landing between the vault's read and its write.
private final class SyncingItems: SecureItemStore, @unchecked Sendable {
    private let inner = InMemorySecureItemStore()
    private let lock = NSLock()
    private var hook: (account: String, body: @Sendable () -> Void)?

    func afterNextLoad(of account: String, _ body: @escaping @Sendable () -> Void) {
        lock.withLock { hook = (account, body) }
    }

    func save(_ data: Data, account: String) throws { try inner.save(data, account: account) }
    func delete(account: String) throws { try inner.delete(account: account) }

    func load(account: String) throws -> Data? {
        let data = try inner.load(account: account)
        let due: (@Sendable () -> Void)? = lock.withLock {
            guard let hook, hook.account == account else { return nil }
            self.hook = nil
            return hook.body
        }
        due?()
        return data
    }
}
