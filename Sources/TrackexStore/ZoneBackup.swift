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
///   transaction.
/// - Edits, syncs and the owner's actions run one at a time on one serial queue, in the order they were asked
///   for, so a later edit is never overwritten by an earlier one that was still writing the item.
/// - An unreadable item is preserved. A later successful read can merge it with the local zones.
/// - A union of the local zones and the item with more than `ZoneLimitReached.maximum` active zones is refused
///   whole (`Backup.overLimit`): nothing from the item is applied, the item is not written, nothing is adopted. A
///   local edit still commits, within the limit. Removing zones until the union fits lets the next merge through:
///   an edit here merges at once, and a change made elsewhere is found by the foreground and timed retries.
///   `Status.refusal` says how far over the union is and whether removing zones here can be enough.
/// - Settled: any store an earlier build created, an adopted snapshot (one that brought this phone a record it
///   did not have, or an item kept empty on purpose), or the owner's choice ("Start without zones", "No zones to
///   restore", "Done adding zones"). Saving a zone is not a choice: a fresh install stays unsettled while the
///   owner adds zones, and the item holding only this phone's own edits is not an adoption. An adoption is kept in
///   the store in the same transaction, so a relaunch stays settled. Until then tracking, the watch zone list and
///   imports wait. Uploads and stored points are never touched by the restore. Waiters are released only after
///   the transaction that settled them has committed.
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
        /// The item exists but cannot be read. Its bytes are preserved.
        case unreadable

        /// The zones here and in the item are too many together; both are left as they are.
        public static let overLimit = Backup.notSaved(
            reason: "this phone and the backup hold more than \(ZoneLimitReached.maximum) zones together")
    }

    /// Why the last merge was refused (`Backup.overLimit`).
    public struct Refusal: Sendable, Hashable {
        /// Active zones in the union beyond the limit.
        public var excess: Int
        /// False when the zones that are only in the item pass the limit by themselves, so removing every zone on
        /// this phone would not let the merge through.
        public var fixableHere: Bool

        public init(excess: Int, fixableHere: Bool) {
            self.excess = excess
            self.fixableHere = fixableHere
        }
    }

    public struct Status: Sendable, Hashable {
        public var backup: Backup
        public var settled: Bool
        /// Live zones on this phone, inactive ones included.
        public var zoneCount: Int
        /// Live zones kept but not applied: centred beyond `ZoneCircle.maxZoneCentreLatitude` (restored from a
        /// backup made before the limit). Shown in Diagnostics.
        public var inactiveZoneCount = 0
        /// Set exactly while the last merge was refused for the zone limit.
        public var refusal: Refusal?
    }

    private let store: PhoneStore
    private let vault: any ZoneSnapshotVault
    private let ownerChose: @Sendable () -> Bool
    /// Read once: whether this build created the store empty and nothing was adopted since
    /// (`PhoneStore.isFreshInstall`).
    private let freshInstall: Bool
    /// Every read-merge-write of the item runs here, one at a time and in order.
    private let queue = DispatchQueue(label: "eu.bolyki.trackex.zone-backup")
    private let onQueue = DispatchSpecificKey<Bool>()
    private let lock = NSLock()
    private var backup: Backup = .unknown
    private var isSettled = false
    private var zoneCount = 0
    private var inactiveZoneCount = 0
    private var refusal: Refusal?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var settledHandlers: [@Sendable () -> Void] = []
    private var retry: Task<Void, Never>?
    private var stopped = false

    /// - Parameter noZonesConfirmed: whether the owner chose "Start without zones", "No zones to restore" or
    ///   "Done adding zones" (persisted by the caller).
    public init(store: PhoneStore, vault: any ZoneSnapshotVault, noZonesConfirmed: @escaping @Sendable () -> Bool = { false }) {
        self.store = store
        self.vault = vault
        ownerChose = noZonesConfirmed
        // A store that cannot say counts as upgraded: tracking never stops on a read failure.
        freshInstall = (try? store.isFreshInstall()) ?? false
        queue.setSpecific(key: onQueue, value: true)
    }

    deinit { retry?.cancel() }

    public var status: Status {
        lock.withLock {
            Status(
                backup: backup, settled: isSettled, zoneCount: zoneCount, inactiveZoneCount: inactiveZoneCount,
                refusal: refusal)
        }
    }

    public var settled: Bool { lock.withLock { isSettled } }

    /// Returns once the zones are settled.
    public func waitUntilSettled() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let ready = lock.withLock {
                if isSettled || stopped { return true }
                waiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    /// Runs `handler` once when the zones become settled (at once when they already are).
    public func onSettled(_ handler: @escaping @Sendable () -> Void) {
        let now = lock.withLock {
            if stopped { return false }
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
            try await self.edit(change)
            return true
        }
    }

    public func detach() { store.zoneEditHook.install(nil) }

    /// Drains the current Keychain operation and prevents the retired backup from saving again.
    public func stop() {
        detach()
        serially {
            let released = lock.withLock {
                stopped = true
                retry?.cancel()
                retry = nil
                settledHandlers = []
                defer { waiters = [] }
                return waiters
            }
            released.forEach { $0.resume() }
        }
    }

    /// Read, merge, write the item, then apply locally in a short transaction. Safe to call at any time and from
    /// any thread; waits for an edit in progress and returns the new status.
    @discardableResult
    public func sync() -> Status {
        serially { if !stopped { syncNow() } }
        return status
    }

    /// Call after the owner chose "Start without zones", "No zones to restore" or "Done adding zones" (and the
    /// caller persisted it).
    public func noZonesChosen() {
        serially {
            guard !stopped else { return }
            if let local = try? store.zoneStore.snapshot() { refresh(local, adopted: false) }
        }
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
            guard !stopped else { task.cancel(); return }
            retry?.cancel()
            retry = task
        }
    }

    /// One zone edit, queued behind every edit and sync asked for before it.
    func edit(_ change: ZoneRecord) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                do {
                    guard !self.stopped else { throw CancellationError() }
                    try self.editNow(change)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Runs `body` on the serial queue and waits for it; runs it in place when already there.
    private func serially(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: onQueue) == true { return body() }
        queue.sync(execute: body)
    }

    private func syncNow() {
        let local: ZoneSnapshot
        do {
            local = try store.zoneStore.snapshot()
        } catch {
            setBackup(.notSaved(reason: "the zone store could not be read"))
            return
        }
        guard let read = readItem(local) else { return }
        guard let remote = read else {
            if local.isEmpty { setBackup(.empty) } else { write(local) }
            refresh(local, adopted: false)
            return
        }
        let merged = ZoneSnapshotMerge.merge(local, remote)
        if Self.isOverLimit(merged, of: local, remote) {
            refuse(merged, local: local)
            refresh(local, adopted: false)
            return
        }
        let adopted = Self.adopts(remote, union: merged, local: local)
        if merged != remote { write(merged) } else { setBackup(.saved) }
        let settle = adopted && needsSettling
        do {
            if merged != local {
                try store.zoneStore.apply(merged, settle: settle)
            } else if settle {
                try store.markZonesAdopted()
            }
        } catch {
            setBackup(.notSaved(reason: "the backup could not be restored"))
            refresh(local, adopted: false)
            return
        }
        refresh(merged, adopted: adopted)
    }

    /// One zone edit (DEC-062): read the item, set the edit's version one above the local and the item's copy of
    /// that zone, write the merged snapshot, then apply it locally in a short transaction. An item that cannot be
    /// read or written leaves the backup "not saved" (or unreadable) and the edit still commits locally. A new zone
    /// beyond the limit is refused before anything is written; edits run one at a time, so the count holds.
    private func editNow(_ change: ZoneRecord) throws {
        let local = try store.zoneStore.snapshot()
        if change.zone != nil, local.record(change.id)?.zone?.circle.staysWithinMapLatitudes != true,
           local.activeZoneCount >= ZoneLimitReached.maximum {
            throw ZoneLimitReached()
        }
        // Nil when the item could not be read: then nothing is written over it.
        let read = readItem(local)
        let remote = read ?? nil
        var record = change
        record.version = max(local.record(change.id)?.version ?? 0, remote?.record(change.id)?.version ?? 0) + 1
        let edited = ZoneSnapshotMerge.merge(local, ZoneSnapshot(records: [record]))
        let merged = remote.map { ZoneSnapshotMerge.merge(edited, $0) } ?? edited
        if let remote, Self.isOverLimit(merged, of: edited, remote) {
            try store.zoneStore.apply(edited)
            refuse(merged, local: edited)
            refresh(try store.zoneStore.snapshot(), adopted: false)
            return
        }
        let adopted = remote.map { Self.adopts($0, union: merged, local: edited) } ?? false
        if read != nil {
            if merged != remote { write(merged) } else { setBackup(.saved) }
        }
        var settledHere = adopted
        do {
            try store.zoneStore.apply(merged, settle: adopted && needsSettling)
        } catch {
            // A record from the item this phone cannot hold: the edit alone still commits.
            try store.zoneStore.apply(edited)
            settledHere = false
            // The item holds records this phone has not taken yet: keep the retry running until a sync adopts them.
            if read != nil { setBackup(.notSaved(reason: "the backup could not be restored")) }
        }
        refresh(try store.zoneStore.snapshot(), adopted: settledHere)
    }

    /// Whether the item brings this phone something: a record it lacks or that wins over its own, or an item
    /// kept empty on purpose. The item holding only this phone's own edits is not an adoption.
    private static func adopts(_ remote: ZoneSnapshot, union: ZoneSnapshot, local: ZoneSnapshot) -> Bool {
        remote.isEmpty || union != local
    }

    /// Whether taking the union would give either side more zones than the limit. When both sides already hold
    /// exactly the union (a list stored before the limit was enforced), there is nothing to refuse.
    private static func isOverLimit(_ union: ZoneSnapshot, of local: ZoneSnapshot, _ remote: ZoneSnapshot) -> Bool {
        union.activeZoneCount > ZoneLimitReached.maximum && (union != local || union != remote)
    }

    /// Whether an adoption still has to be kept in the store.
    private var needsSettling: Bool { freshInstall && !settled }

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
        refresh(local, adopted: false)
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

    private func setBackup(_ value: Backup, refusal: Refusal? = nil) {
        lock.withLock {
            backup = value
            self.refusal = refusal
        }
    }

    private func refuse(_ union: ZoneSnapshot, local: ZoneSnapshot) {
        let here = Set(local.zones.map(\.id))
        let elsewhere = union.zones.filter { !here.contains($0.id) && $0.circle.staysWithinMapLatitudes }.count
        setBackup(.overLimit, refusal: Refusal(
            excess: union.activeZoneCount - ZoneLimitReached.maximum,
            fixableHere: elsewhere <= ZoneLimitReached.maximum))
    }

    /// Called only after the records it sees, and an adoption, have committed.
    private func refresh(_ local: ZoneSnapshot, adopted: Bool) {
        let nowSettled = !freshInstall || adopted || ownerChose()
        let released: ([CheckedContinuation<Void, Never>], [@Sendable () -> Void]) = lock.withLock {
            zoneCount = local.zones.count
            inactiveZoneCount = local.zones.filter { !$0.circle.staysWithinMapLatitudes }.count
            guard nowSettled, !isSettled else { return ([], []) }
            isSettled = true
            defer { waiters = []; settledHandlers = [] }
            return (waiters, settledHandlers)
        }
        released.0.forEach { $0.resume() }
        released.1.forEach { $0() }
    }
}
