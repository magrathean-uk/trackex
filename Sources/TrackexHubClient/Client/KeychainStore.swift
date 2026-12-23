// Source: teslatlas-service (app/Teslatlas/Core/Security/KeychainManager.swift), AGPL-3.0-only, lifted and trimmed
// to the generic-password calls the hub credential needs.
// Copied on 12 November 2026, when the donor file stood at commit 68ecfadf3 of magrathean-uk/tesatlas.
import Foundation
import Security

/// Where the hub credential record lives. The app uses `KeychainStore`; host tests use an in-memory store.
public protocol SecureItemStore: Sendable {
    func save(_ data: Data, account: String) throws
    /// Nil when no item exists for `account`.
    func load(account: String) throws -> Data?
    /// Succeeds when the item is already absent.
    func delete(account: String) throws
}

public enum KeychainStoreError: Error, Equatable, Sendable {
    case status(OSStatus)
    case invalidItemFormat
}

/// Generic-password items in one Keychain service. By default this device only and never synchronised (the
/// hub bearer). With `synchronizable` the items go to iCloud Keychain when it is on, and otherwise stay on this
/// phone across deleting and reinstalling the app (the zone snapshot, DEC-055); a synchronisable item cannot be
/// ThisDeviceOnly, so it is readable after the first unlock.
public struct KeychainStore: SecureItemStore {
    public let service: String
    public let synchronizable: Bool

    public init(service: String = "com.magrathean.trackex.hub", synchronizable: Bool = false) {
        self.service = service
        self.synchronizable = synchronizable
    }

    /// Shared by insert and update so a replacement cannot weaken protection.
    var protection: [String: Any] { [
        kSecAttrAccessible as String: synchronizable
            ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        kSecAttrSynchronizable as String: (synchronizable ? kCFBooleanTrue : kCFBooleanFalse) as Any
    ] }

    private func lookup(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: (synchronizable ? kCFBooleanTrue : kCFBooleanFalse) as Any
        ]
    }

    public func save(_ data: Data, account: String) throws {
        var query = lookup(account)
        query.merge(protection) { _, new in new }
        query[kSecValueData as String] = data
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecDuplicateItem {
            var attributes = protection
            attributes[kSecValueData as String] = data
            // Accessibility belongs in the update payload, not the lookup predicate.
            let update = SecItemUpdate(lookup(account) as CFDictionary, attributes as CFDictionary)
            guard update == errSecSuccess else { throw KeychainStoreError.status(update) }
        } else if status != errSecSuccess {
            throw KeychainStoreError.status(status)
        }
    }

    public func load(account: String) throws -> Data? {
        var query = lookup(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainStoreError.status(status) }
        guard let data = item as? Data else { throw KeychainStoreError.invalidItemFormat }
        return data
    }

    public func delete(account: String) throws {
        try Self.checkDelete(SecItemDelete(deleteQuery(account) as CFDictionary))
    }

    /// Matches the item whatever its synchronisable flag, so an erase also removes a copy saved before the
    /// flag changed or restored from iCloud Keychain.
    func deleteQuery(_ account: String) -> [String: Any] {
        var query = lookup(account)
        query[kSecAttrSynchronizable as String] = kSecAttrSynchronizableAny
        return query
    }

    /// A missing item is already deleted.
    static func checkDelete(_ status: OSStatus) throws {
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainStoreError.status(status) }
    }
}

/// A process-local store for host tests and previews; nothing leaves memory.
public final class InMemorySecureItemStore: SecureItemStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    public init() {}

    public func save(_ data: Data, account: String) throws {
        lock.withLock { items[account] = data }
    }

    public func load(account: String) throws -> Data? {
        lock.withLock { items[account] }
    }

    public func delete(account: String) throws {
        lock.withLock { items[account] = nil }
    }
}
