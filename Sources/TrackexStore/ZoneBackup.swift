import Foundation
import TrackexCore

/// Keeps every zone record in a snapshot outside the app's container (the synchronisable Keychain item,
/// DEC-055) and brings it back after a reinstall, merging per zone (DEC-061).
///
/// - `sync()` always reads, merges and writes: newer records from the item are applied to the store in one
///   transaction, and the item gets the merged snapshot when it lacks anything. It runs at launch, on every
///   foreground and on a timer while the zones are not settled or the last write failed.
/// - Every zone edit writes the merged snapshot to the item before its SQLite transaction commits
///   (`PhoneStore.zoneEditHook`); a failed write still commits the edit and is marked "not saved".
/// - An unreadable item is never overwritten automatically; `replaceBackup()` does it on the owner's word.
/// - Settled: the store holds a zone record (a zone, or a tombstone of one), or the owner said there are
///   none to restore. Until then imports, the watch zone list and point uploads wait (tracking records). A
///   snapshot adopted while not settled first discards unsent points inside its zones, in the same transaction.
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
    private let noZonesConfirmed: @Sendable () -> Bool
    private let lock = NSLock()
    private var backup: Backup = .unknown
    private var isSettled = false
    private var zoneCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var settledHandlers: [@Sendable () -> Void] = []
    private var retry: Task<Void, Never>?

    /// - Parameter noZonesConfirmed: whether the owner chose "No zones to restore" (persisted by the caller).
    public init(store: PhoneStore, vault: any ZoneSnapshotVault, noZonesConfirmed: @escaping @Sendable () -> Bool = { false }) {
        self.store = store
        self.vault = vault
        self.noZonesConfirmed = noZonesConfirmed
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

    /// Installs the edit hook, so every zone save and remove writes the merged snapshot before it commits.
    public func attach() {
        store.zoneEditHook.install { [weak self] local in self?.beforeCommit(local) }
    }

    public func detach() { store.zoneEditHook.install(nil) }

    /// Read, merge, apply, write, in one store transaction so no edit interleaves. Safe to call at any time and
    /// from any thread except inside a zone edit; returns the new status.
    @discardableResult
    public func sync() -> Status {
        do {
            try store.zoneStore.exclusively { records in
                let local = try records.snapshot()
                let wasSettled = !local.isEmpty || noZonesConfirmed()
                let remote: ZoneSnapshot?
                do {
                    remote = try vault.load()
                } catch ZoneSnapshotError.unreadable {
                    // Never overwritten automatically; the local list stays as it is.
                    setBackup(.unreadable)
                    refresh(local)
                    return
                } catch {
                    setBackup(.notSaved(reason: "the backup could not be read"))
                    refresh(local)
                    return
                }
                var current = local
                if let remote {
                    let merged = ZoneSnapshotMerge.merge(local, remote)
                    if merged != local {
                        // Adopted while not settled: points recorded inside these zones meanwhile never leave.
                        do {
                            try records.apply(merged, discardingUnsentPointsInside: !wasSettled)
                        } catch {
                            throw RestoreFailed()
                        }
                        current = merged
                    }
                }
                if current.isEmpty, remote?.isEmpty ?? true {
                    setBackup(.empty)
                } else if current != remote {
                    write(current)
                } else {
                    setBackup(.saved)
                }
                refresh(current)
            }
        } catch is RestoreFailed {
            setBackup(.notSaved(reason: "the backup could not be restored"))
        } catch {
            setBackup(.notSaved(reason: "the zone store could not be read"))
        }
        return status
    }

    private struct RestoreFailed: Error {}

    /// "Replace zone backup" (Diagnostics): overwrites an unreadable item with this phone's records.
    @discardableResult
    public func replaceBackup() -> Status {
        do {
            try store.zoneStore.exclusively { records in
                let local = try records.snapshot()
                write(local)
                refresh(local)
            }
        } catch {
            setBackup(.notSaved(reason: "the zone store could not be read"))
        }
        return status
    }

    /// Call after the owner chose "No zones to restore" (and the caller persisted it).
    public func noZonesChosen() {
        if let local = try? store.zoneStore.snapshot() { refresh(local) }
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

    /// The edit hook: merges the new local records with the item and writes the result before the edit commits.
    /// Returns the merged snapshot for the edit's transaction to apply, or nil to commit the edit as it is.
    func beforeCommit(_ local: ZoneSnapshot) -> ZoneSnapshot? {
        let remote: ZoneSnapshot?
        do {
            remote = try vault.load()
        } catch ZoneSnapshotError.unreadable {
            setBackup(.unreadable)
            refresh(local)
            return nil
        } catch {
            setBackup(.notSaved(reason: "the backup could not be read"))
            refresh(local)
            return nil
        }
        let merged = remote.map { ZoneSnapshotMerge.merge(local, $0) } ?? local
        if merged != remote { write(merged) } else { setBackup(.saved) }
        refresh(merged)
        return merged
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

    private func refresh(_ local: ZoneSnapshot) {
        let nowSettled = !local.isEmpty || noZonesConfirmed()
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
