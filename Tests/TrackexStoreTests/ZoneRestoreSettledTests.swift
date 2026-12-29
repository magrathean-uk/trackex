import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// DEC-062: only a fresh install waits for its zones; an edit's version beats the item's copy; the Keychain is
/// used outside the store's transactions and the settled state is released only after a commit.
@Suite struct ZoneRestoreSettledTests {
    /// DEC-062: only a store this build created empty waits; an upgraded store is settled at once, zones or not.
    @Test func anUpgradedStoreWithoutZonesIsSettledAtOnce() throws {
        let owners = BackupOwners()
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "0015-import-undo")
        let store = try PhoneStore(writer: queue, clock: { Date() }, zoneFilter: ZoneFilter(), fault: nil)
        #expect(try !store.isFreshInstall())
        let (_, backup) = try owners.phone(MemoryVault(), store: store)
        #expect(backup.status == .init(backup: .empty, settled: true, zoneCount: 0))
    }

    @Test func aFreshStoreStaysUnsettledAcrossRelaunchesUntilTheOwnerChooses() throws {
        let owners = BackupOwners()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("trackex.sqlite").path
        let vault = MemoryVault()
        #expect(try PhoneStore(path: path).isFreshInstall())
        do {
            let (_, first) = try owners.phone(vault, store: try PhoneStore(path: path))
            #expect(!first.settled)
        }
        owners.release()
        do {
            let (_, relaunched) = try owners.phone(vault, store: try PhoneStore(path: path))
            #expect(!relaunched.settled)
        }
        owners.release()
        // "Start without zones" (or "No zones to restore"), kept by the caller.
        let (_, chosen) = try owners.phone(vault, store: try PhoneStore(path: path), noZones: true)
        #expect(chosen.settled)
    }

    /// N22 fix 3: saving a zone on a fresh install is not a choice. Its own write read back from the item is not an
    /// adoption either; only "Done adding zones" (or the other choices, kept by the caller) settles it.
    @Test func savingAZoneOnAFreshInstallDoesNotSettleUntilTheOwnerIsDone() async throws {
        let owners = BackupOwners()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("trackex.sqlite").path
        let vault = MemoryVault()
        do {
            let (store, backup) = try owners.phone(vault, store: try PhoneStore(path: path))
            try await store.zoneStore.save(backupZone("Work"))
            #expect(!backup.settled && vault.kept?.zones.count == 1)
            #expect(!backup.sync().settled)
        }
        owners.release()
        do {
            let (_, relaunched) = try owners.phone(vault, store: try PhoneStore(path: path))
            #expect(!relaunched.settled)
        }
        owners.release()
        let (_, done) = try owners.phone(vault, store: try PhoneStore(path: path), noZones: true)
        #expect(done.settled)
    }

    /// An adopted snapshot settles for good: the relaunch finds the same records here and in the item.
    @Test func anAdoptedSnapshotStaysSettledAfterARelaunch() throws {
        let owners = BackupOwners()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("trackex.sqlite").path
        let vault = MemoryVault(ZoneSnapshot(records: [ZoneRecord(zone: backupZone("Home"), version: 2, modifiedMs: 1)]))
        do {
            let (_, first) = try owners.phone(vault, store: try PhoneStore(path: path))
            #expect(first.settled)
        }
        owners.release()
        let (_, relaunched) = try owners.phone(vault, store: try PhoneStore(path: path))
        #expect(relaunched.settled)
    }

    /// N22 fix 3: edits run one at a time. A save that stalls in the Keychain and a later save of the same zone end
    /// with the later edit both in SQLite and in the item.
    @Test func twoOverlappingSavesKeepTheLaterEditInTheStoreAndTheItem() async throws {
        let owners = BackupOwners()
        let vault = MemoryVault()
        let (store, _) = try owners.phone(vault, store: try upgradedStore())
        let zone = backupZone("A")
        try await store.zoneStore.save(zone)
        let entered = Mutex(false), release = DispatchSemaphore(value: 0)
        vault.afterNextLoad {
            entered.withLock { $0 = true }
            release.wait()
        }
        var first = zone, later = zone
        first.circle.radiusMetres = 150
        later.circle.radiusMetres = 250
        let slow = Task { try await store.zoneStore.save(first) }
        try await requireEvent("the first save reached the stalled vault read") { entered.withLock { $0 } }
        let quick = Task { try await store.zoneStore.save(later) }
        try await Task.sleep(for: .milliseconds(100))
        release.signal()
        try await slow.value
        try await quick.value
        #expect(try await store.zoneStore.zones().map(\.circle.radiusMetres) == [250])
        #expect(vault.kept?.zones.map(\.circle.radiusMetres) == [250])
    }

    /// DEC-062 item 3: the edit's version is above the item's record of that zone, so a newer remote record that
    /// this phone has not merged yet never wins over a fresh local edit.
    @Test func aFreshEditWinsOverANewerRemoteRecordOfTheSameZone() async throws {
        let owners = BackupOwners()
        let vault = MemoryVault()
        let a = backupZone("A"), b = backupZone("B", metresNorth: 600)
        let (store, backup) = try owners.phone(vault)
        try await store.zoneStore.save(a)
        try await store.zoneStore.save(b)
        // Another phone edited both three times; this phone has not synced since.
        var elsewhereA = a, elsewhereB = b
        elsewhereA.name = "A elsewhere"
        elsewhereB.name = "B elsewhere"
        vault.put(ZoneSnapshot(records: [
            ZoneRecord(zone: elsewhereA, version: 3, modifiedMs: 1), ZoneRecord(zone: elsewhereB, version: 3, modifiedMs: 1)
        ]))
        try await store.zoneStore.remove(id: a.id)
        var renamed = b
        renamed.name = "B here"
        try await store.zoneStore.save(renamed)
        #expect(try await store.zoneStore.zones() == [renamed])
        #expect(vault.kept?.record(a.id)?.deleted == true && vault.kept?.record(a.id)?.version == 4)
        #expect(vault.kept?.record(b.id)?.version == 4 && vault.kept?.zones == [renamed])
        backup.sync()
        #expect(try await store.zoneStore.zones() == [renamed])
    }

    /// DEC-062 item 4: waiters and handlers go on only once the adoption has committed; a rolled-back adoption
    /// leaves the zones unsettled.
    @Test func settledIsReleasedOnlyAfterTheAdoptionCommits() async throws {
        let failNext = Mutex(true)
        let store = try PhoneStore(writer: DatabaseQueue(), clock: { Date() }, zoneFilter: ZoneFilter(), fault: { step in
            guard step == .zoneRecordsApplied, failNext.withLock({ value in defer { value = false }; return value }) else { return }
            throw CocoaError(.fileWriteUnknown)
        })
        let home = backupZone("Home")
        let vault = MemoryVault(ZoneSnapshot(records: [ZoneRecord(zone: home, version: 1, modifiedMs: 1)]))
        let backup = ZoneBackup(store: store, vault: vault)
        let seen = PublishedZones()
        backup.onSettled { if let zones = try? store.zoneStore.snapshot().zones { seen.set(zones) } }
        backup.sync()
        #expect(!backup.settled && seen.value == nil)
        #expect(try store.zoneStore.snapshot().isEmpty)
        #expect(backup.sync().settled)
        #expect(seen.value == [home])
    }

    /// What a store write attempted from inside a stalled vault call did.
    private enum ProbeOutcome: Sendable, Equatable {
        /// The worker thread never ran: the machine was too busy, which says nothing about the writer.
        case neverStarted
        /// The worker ran and its write did not finish: it waited on the writer, which the stalled caller holds.
        case blockedOnWriter
        /// The write finished by throwing.
        case failed
        case completed
    }

    /// Runs a store write on its own thread while the caller (a vault call) is stalled, and tells apart a worker
    /// that never started, one waiting on the writer and a write that failed. The default waits are bounds on a lost
    /// event, not budgets: a loaded machine delays "started", never turns it into "blocked".
    private static func probeWrite(
        _ store: PhoneStore, sql: String = "SELECT 1", completionSeconds: Double = 60
    ) -> ProbeOutcome {
        let started = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        let result = Mutex(ProbeOutcome.failed)
        let thread = Thread {
            started.signal()
            do {
                try store.writer.write { db in try db.execute(sql: sql) }
                result.withLock { $0 = .completed }
            } catch {}
            done.signal()
        }
        thread.start()
        guard started.wait(timeout: .now() + 60) == .success else { return .neverStarted }
        guard done.wait(timeout: .now() + completionSeconds) == .success else { return .blockedOnWriter }
        return result.withLock { $0 }
    }

    /// DEC-062 item 4: the Keychain is read and written outside the store's write transaction, so a Keychain
    /// stall never holds tracking writes. Ordering, not elapsed time: a write started while a read or a save is
    /// stalled completes before the vault call is let go.
    @Test func keychainCallsRunOutsideTheStoreTransaction() async throws {
        let owners = BackupOwners()
        let vault = MemoryVault()
        let (store, backup) = try owners.phone(vault)
        let outcomes = Mutex<[String: ProbeOutcome]>([:])
        func probe(_ name: String) -> @Sendable () -> Void {
            {
                let outcome = Self.probeWrite(store)
                outcomes.withLock { $0[name] = outcome }
            }
        }
        vault.afterNextLoad(probe("edit load"))
        vault.beforeNextSave(probe("edit save"))
        try await store.zoneStore.save(backupZone("A"))
        #expect(outcomes.withLock { $0 } == ["edit load": .completed, "edit save": .completed])

        // An item that lacks this phone's zone, so the sync has something to save.
        outcomes.withLock { $0 = [:] }
        vault.put(ZoneSnapshot(records: []))
        vault.afterNextLoad(probe("sync load"))
        vault.beforeNextSave(probe("sync save"))
        backup.sync()
        #expect(outcomes.withLock { $0 } == ["sync load": .completed, "sync save": .completed])
    }

    /// The control for the test above: with the writer held around a vault call, its probe reports it blocked.
    @Test(arguments: [false, true])
    func theWriteProbeSeesAVaultCallInsideAStoreTransaction(duringSave: Bool) throws {
        let store = try PhoneStore.inMemory()
        let vault = MemoryVault()
        let outcome = Mutex<ProbeOutcome?>(nil)
        let probe: @Sendable () -> Void = {
            let seen = Self.probeWrite(store, completionSeconds: 1)
            outcome.withLock { $0 = seen }
        }
        if duringSave { vault.beforeNextSave(probe) } else { vault.afterNextLoad(probe) }
        try store.writer.write { _ in
            if duringSave { try vault.save(ZoneSnapshot(records: [])) } else { _ = try vault.load() }
        }
        #expect(outcome.withLock { $0 } == .blockedOnWriter)
    }

    @Test func theWriteProbeReportsAFailedWrite() throws {
        let store = try PhoneStore.inMemory()
        #expect(Self.probeWrite(store, sql: "SELECT * FROM no_such_table") == .failed)
    }
}

/// Waits for an event, not a time: the bound only turns a lost event into a failure that says what was missing.
private nonisolated(nonsending) func requireEvent(_ what: String, seconds: Double = 60, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    try #require(condition(), "never happened: \(what)")
}
