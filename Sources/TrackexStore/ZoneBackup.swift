import Foundation
import TrackexCore

/// Keeps every zone record in a snapshot outside the app's container (the synchronisable Keychain item,
/// DEC-055) and brings it back after a reinstall, merging per zone (DEC-061, DEC-062).
///
/// - `sync()` reads the local records and the item, merges, writes the item when it lacks anything, then applies
///   the winning records locally in one short transaction. It runs at launch, on every foreground and on a timer
///   while the zones are not settled or the last write failed.
/// - Every zone edit goes through `edit(_:)` (`PhoneStore.zoneEditHook`): read the item, give the edit a version
///   one above both the local and the item's copy of that zone, write the merged snapshot, then commit locally. A
///   failed write still commits the edit and is marked "not saved". No Keychain call runs inside a SQLite
///   transaction; a race between two writers converges on the next sync.
/// - An unreadable item is never overwritten automatically; `replaceBackup()` does it on the owner's word.
/// - Settled: any store an earlier build created, a zone record on this phone, a readable snapshot, or the owner's
///   choice ("Start without zones", "No zones to restore"). Only a fresh install is unsettled; until then tracking,
///   the watch zone list and imports wait. Uploads and stored points are never touched by the restore.
///   Waiters are released only after the transaction that settled them has committed.
///
/// Zone centres are never logged.
public final class ZoneBackup: @unchecked Sendable {
    public enum Backup: Sendable, Hashable {
        /// Not checked yet.
        case unknown
        /// Nothing to keep: no zone record on this phone and none in the item.
        case empty
        /// The item holds everything this phone has.
        case saved
        /// The last write or read failed; tried again on the next foreground, timer or edit.
        case notSaved(reason: String)
        /// The item exists but cannot be read. Kept as it is until the owner replaces it.
        case unreadable
    }

    public struct Status: Sendable, Hashable {
        public var backup: Backup
        public var settled: Bool
        /// Live zones on this phone.
        public var zoneCount: Int
    }

    private let store: PhoneStore
    private let vault: any ZoneSnapshotVault
    private let ownerChose: @Sendable () -> Bool
    /// Read once: whether this build created the store empty (`PhoneStore.isFreshInstall`).
    private let freshInstall: Bool
    private let lock = NSLock()
    private var backup: Backup = .unknown
    private var isSettled = false
    private var zoneCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var settledHandlers: [@Sendable () -> Void] = []
    private var retry: Task<Void, Never>?

    /// - Parameter noZonesConfirmed: whether the owner chose "Start without zones" or "No zones to restore"
    ///   (persisted by the caller).
    public init(store: PhoneStore, vault: any ZoneSnapshotVault, noZonesConfirmed: @escaping @Sendable () -> Bool = { false }) {
        self.store = store
        self.vault = vault
        ownerChose = noZonesConfirmed
        // A store that cannot say counts as upgraded: tracking never stops on a read failure.
        freshInstall = (try? store.isFreshInstall()) ?? false
    }

    deinit { retry?.cancel() }

    public var status: Status { lock.withLock { Status(backup: backup, settled: isSettled, zoneCount: zoneCount) } }

    public var settled: Bool { lock.withLock { isSettled } }

    /// Returns once the zones are settled.
    public func waitUntilSettled() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock {
                if isSettled { return true }
                waiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    /// Runs `handler` once when the zones become settled (at once when they already are).
    public func onSettled(_ handler: @escaping @Sendable () -> Void) {
        let now = lock.withLock {
            if isSettled { return true }
            settledHandlers.append(handler)
            return false
        }
        if now { handler() }
    }

    /// Installs the edit hook, so every zone save and remove goes through `edit(_:)`.
    public func attach() {
        store.zoneEditHook.install { [weak self] change in
            guard let self else { return false }
            try self.edit(change)
            return true
        }
    }

    public func detach() { store.zoneEditHook.install(nil) }

    /// Read, merge, write the item, then apply locally in a short transaction. Safe to call at any time and from
    /// any thread; returns the new status.
    @discardableResult
    public func sync() -> Status {
        let local: ZoneSnapshot
        do {
            local = try store.zoneStore.snapshot()
        } catch {
            setBackup(.notSaved(reason: "the zone store could not be read"))
            return status
        }
        guard let read = readItem(local) else { return status }
        guard let remote = read else {
            if local.isEmpty { setBackup(.empty) } else { write(local) }
            refresh(local, snapshotRead: false)
            return status
        }
        let merged = ZoneSnapshotMerge.merge(local, remote)
        if merged != remote { write(merged) } else { setBackup(.saved) }
        if merged != local {
            do {
                try store.zoneStore.apply(merged)
            } catch {
                setBackup(.notSaved(reason: "the backup could not be restored"))
                refresh(local, snapshotRead: false)
                return status
            }
        }
        refresh(merged, snapshotRead: true)
        return status
    }

    /// "Replace zone backup" (Diagnostics): overwrites an unreadable item with this phone's records.
    @discardableResult
    public func replaceBackup() -> Status {
        do {
            let local = try store.zoneStore.snapshot()
            write(local)
            refresh(local, snapshotRead: false)
        } catch {
            setBackup(.notSaved(reason: "the zone store could not be read"))
        }
        return status
    }

    /// Call after the owner chose "Start without zones" or "No zones to restore" (and the caller persisted it).
    public func noZonesChosen() {
        if let local = try? store.zoneStore.snapshot() { refresh(local, snapshotRead: false) }
    }

    /// Retries `sync()` every `interval` seconds while the zones are not settled or the item is not saved.
    public func startRetrying(every interval: TimeInterval) {
        let task = Task.detached { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard let self else { return }
                let state = self.status
                if state.settled, state.backup == .saved || state.backup == .empty || state.backup == .unreadable { continue }
                self.sync()
            }
        }
        lock.withLock {
            retry?.cancel()
            retry = task
        }
    }

    /// One zone edit (DEC-062): read the item, set the edit's version one above the local and the item's copy of
    /// that zone, write the merged snapshot, then apply it locally in a short transaction. An item that cannot be
    /// read or written leaves the backup "not saved" (or unreadable) and the edit still commits locally.
    func edit(_ change: ZoneRecord) throws {
        let local = try store.zoneStore.snapshot()
        // Nil when the item could not be read: then nothing is written over it.
        let read = readItem(local)
        let remote = read ?? nil
        var record = change
        record.version = max(local.record(change.id)?.version ?? 0, remote?.record(change.id)?.version ?? 0) + 1
        let edited = ZoneSnapshotMerge.merge(local, ZoneSnapshot(records: [record]))
        let merged = remote.map { ZoneSnapshotMerge.merge(edited, $0) } ?? edited
        if read != nil {
            if merged != remote { write(merged) } else { setBackup(.saved) }
        }
        do {
            try store.zoneStore.apply(merged)
        } catch {
            // A record from the item this phone cannot hold: the edit alone still commits.
            try store.zoneStore.apply(edited)
        }
        refresh(try store.zoneStore.snapshot(), snapshotRead: remote != nil)
    }

    /// The item: `.some(nil)` when none was ever written; nil when it could not be read, with the state recorded.
    private func readItem(_ local: ZoneSnapshot) -> ZoneSnapshot?? {
        do {
            let remote = try vault.load()
            return .some(remote)
        } catch ZoneSnapshotError.unreadable {
            // Never overwritten automatically; the local list stays as it is.
            setBackup(.unreadable)
        } catch {
            setBackup(.notSaved(reason: "the backup could not be read"))
        }
        refresh(local, snapshotRead: false)
        return nil
    }

    private func write(_ snapshot: ZoneSnapshot) {
        do {
            try vault.save(snapshot)
            setBackup(.saved)
        } catch {
            setBackup(.notSaved(reason: "the backup could not be saved"))
        }
    }

    private func setBackup(_ value: Backup) { lock.withLock { backup = value } }

    /// Called only after the records it sees have committed.
    private func refresh(_ local: ZoneSnapshot, snapshotRead: Bool) {
        let nowSettled = !freshInstall || !local.isEmpty || snapshotRead || ownerChose()
        let released: ([CheckedContinuation<Void, Never>], [@Sendable () -> Void]) = lock.withLock {
            zoneCount = local.zones.count
            guard nowSettled, !isSettled else { return ([], []) }
            isSettled = true
            defer { waiters = []; settledHandlers = [] }
            return (waiters, settledHandlers)
        }
        released.0.forEach { $0.resume() }
        released.1.forEach { $0() }
    }
}
