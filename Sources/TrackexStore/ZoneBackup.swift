import Foundation
import TrackexCore

/// Keeps the zone list in a snapshot outside the app's container (the synchronisable Keychain item,
/// DEC-055) and brings it back after a reinstall.
///
/// `restoreAtLaunch()` runs once per process, synchronously, before onboarding, imports, tracking or the first
/// phone context read the zones: a newer kept snapshot replaces the local zones, a newer local list is
/// written, equal revisions do nothing. `follow()` then writes the snapshot on every zone change; a failed
/// write is tried again at the next change or launch and shows in `status`. Zone centres are never logged.
public final class ZoneBackup: @unchecked Sendable {
    public enum Status: Sendable, Hashable {
        /// The launch restore has not run yet.
        case notRestored
        /// The store never held a zone and no snapshot is kept: nothing to save or restore.
        case empty
        /// The kept snapshot has this revision, equal to the store's.
        case saved(revision: Int)
        /// The kept snapshot could not be read or written; `revision` is the store's.
        case failed(revision: Int, reason: String)
    }

    private let store: GRDBZoneStore
    private let vault: any ZoneSnapshotVault
    private let lock = NSLock()
    private var finished = false
    private var current: Status = .notRestored
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var follower: Task<Void, Never>?

    public init(store: GRDBZoneStore, vault: any ZoneSnapshotVault) {
        self.store = store
        self.vault = vault
    }

    deinit { follower?.cancel() }

    /// True once `restoreAtLaunch()` has run, whatever its result.
    public var restoreFinished: Bool { lock.withLock { finished } }

    public var status: Status { lock.withLock { current } }

    /// Returns once the launch restore has run; what publishes zones to the watch waits on it.
    public func restored() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock {
                if finished { return true }
                waiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    /// The launch restore. Runs once; a second call returns `.none` and changes nothing.
    @discardableResult
    public func restoreAtLaunch() -> ZoneSnapshotMerge.Action {
        guard !restoreFinished else { return .none }
        let action = restore()
        let resumed = lock.withLock {
            finished = true
            defer { waiters = [] }
            return waiters
        }
        resumed.forEach { $0.resume() }
        return action
    }

    private func restore() -> ZoneSnapshotMerge.Action {
        let local: ZoneSnapshot
        do {
            local = try store.snapshot()
        } catch {
            setStatus(.failed(revision: 0, reason: "the zone store could not be read"))
            return .none
        }
        let remote: ZoneSnapshot?
        do {
            remote = try vault.load()
        } catch is DecodingError {
            // A damaged item is treated as absent, so the local list overwrites it when there is one.
            remote = nil
        } catch {
            setStatus(.failed(revision: local.revision, reason: "the backup could not be read"))
            return .none
        }
        let action = ZoneSnapshotMerge.merge(local: local.revision, remote: remote?.revision)
        switch action {
        case .adoptRemote:
            guard let remote else { return .none }
            do {
                try store.replace(with: remote)
                setStatus(.saved(revision: remote.revision))
            } catch {
                setStatus(.failed(revision: local.revision, reason: "the backup could not be restored"))
            }
        case .writeLocal:
            write(local)
        case .none:
            setStatus(local.revision == 0 && remote == nil ? .empty : .saved(revision: local.revision))
        }
        return action
    }

    /// Writes the snapshot on every zone change from now on (the first emission is the stored list).
    public func follow() {
        let updates = store.updates()
        let task = Task { [weak self] in
            for await _ in updates {
                guard let self else { return }
                self.saveIfNewer()
            }
        }
        lock.withLock {
            follower?.cancel()
            follower = task
        }
    }

    /// Writes the local snapshot when it is newer than the kept one. A newer kept snapshot is left for the
    /// next launch restore, so an edit on this phone is never overwritten while the app runs.
    func saveIfNewer() {
        guard let local = try? store.snapshot() else { return }
        if case let .saved(revision) = status, revision == local.revision { return }
        let remote: Int?
        do {
            remote = try vault.load()?.revision
        } catch is DecodingError {
            remote = nil
        } catch {
            setStatus(.failed(revision: local.revision, reason: "the backup could not be read"))
            return
        }
        switch ZoneSnapshotMerge.merge(local: local.revision, remote: remote) {
        case .writeLocal: write(local)
        case .none: if local.revision > 0 || remote != nil { setStatus(.saved(revision: local.revision)) }
        case .adoptRemote: break
        }
    }

    private func write(_ snapshot: ZoneSnapshot) {
        do {
            try vault.save(snapshot)
            setStatus(.saved(revision: snapshot.revision))
        } catch {
            setStatus(.failed(revision: snapshot.revision, reason: "the backup could not be saved"))
        }
    }

    private func setStatus(_ status: Status) { lock.withLock { current = status } }
}
