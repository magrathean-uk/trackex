import Foundation
import TrackexCore

/// The zone snapshot (DEC-055) in its own synchronisable Keychain item, service `eu.bolyki.trackex.zones`.
/// The hub never receives it (A5).
///
/// The Keychain has no compare and swap, so an unreadable item is never written over: a sync could make it
/// readable between the last read and the write, and the write would destroy the records that arrived.
/// "Replace zone backup" writes this phone's records to a second item (`replacementAccount`) instead. Reads
/// merge the two (`ZoneSnapshotMerge`, commutative and idempotent); a later save writes the main item only
/// once it is readable again, merged with its current records, and then removes the replacement.
public struct KeychainZoneVault: ZoneSnapshotVault {
    public static let service = "eu.bolyki.trackex.zones"
    public static let account = "zones"
    /// Holds a replacement for an unreadable main item; synchronised like it, so other phones read it too.
    public static let replacementAccount = "zones.replacement"

    let items: any SecureItemStore

    public init(items: any SecureItemStore = KeychainStore(service: KeychainZoneVault.service, synchronizable: true)) {
        self.items = items
    }

    public func load() throws -> ZoneSnapshot? {
        let replacement = try loadReplacement()
        do {
            let main = try loadMain()
            guard let replacement else { return main }
            return ZoneSnapshotMerge.merge(main ?? .empty, replacement)
        } catch ZoneSnapshotError.unreadable {
            guard let replacement else { throw ZoneSnapshotError.unreadable }
            return replacement
        }
    }

    public func save(_ snapshot: ZoneSnapshot) throws {
        guard try loadReplacement() != nil else {
            return try items.save(snapshot.encoded(), account: Self.account)
        }
        do {
            // Read again just before the write: the main item may have become readable since `snapshot` was
            // merged from the replacement alone, so its current records are merged in, never written over.
            let main = try loadMain()
            try items.save(ZoneSnapshotMerge.merge(main ?? .empty, snapshot).encoded(), account: Self.account)
            // Left behind only when this fails: the next read merges it again, which changes nothing.
            try? items.delete(account: Self.replacementAccount)
        } catch ZoneSnapshotError.unreadable {
            // Another phone's replacement may have synchronised in since `snapshot` was read: merged, not replaced.
            let current = try loadReplacement() ?? .empty
            try items.save(ZoneSnapshotMerge.merge(current, snapshot).encoded(), account: Self.replacementAccount)
        }
    }

    /// Writes `snapshot` beside the main item while that is unreadable, never over it, so a copy that a sync
    /// makes readable at any moment survives and is merged on the next read. False when the main item is
    /// readable (or gone) at the check: the caller merges it as usual.
    public func replaceUnreadable(with snapshot: ZoneSnapshot) throws -> Bool {
        do {
            _ = try loadMain()
            return false
        } catch ZoneSnapshotError.unreadable {
            let merged = try loadReplacement().map { ZoneSnapshotMerge.merge($0, snapshot) } ?? snapshot
            try items.save(merged.encoded(), account: Self.replacementAccount)
            return true
        }
    }

    private func loadMain() throws -> ZoneSnapshot? {
        guard let data = try items.load(account: Self.account) else { return nil }
        return try ZoneSnapshot.decode(data)
    }

    /// Nil when there is none. A damaged replacement counts as none: it only ever held this app's own
    /// records, and the main item or the next replacement supersedes it.
    private func loadReplacement() throws -> ZoneSnapshot? {
        guard let data = try items.load(account: Self.replacementAccount) else { return nil }
        return try? ZoneSnapshot.decode(data)
    }
}
