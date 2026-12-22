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
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "0015-import-undo")
        let store = try PhoneStore(writer: queue, clock: { Date() }, zoneFilter: ZoneFilter(), fault: nil)
        #expect(try !store.isFreshInstall())
        let (_, backup) = try phone(MemoryVault(), store: store)
        #expect(backup.status == .init(backup: .empty, settled: true, zoneCount: 0))
    }

    @Test func aFreshStoreStaysUnsettledAcrossRelaunchesUntilTheOwnerChooses() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("trackex.sqlite").path
        let vault = MemoryVault()
        #expect(try PhoneStore(path: path).isFreshInstall())
        let (_, first) = try phone(vault, store: try PhoneStore(path: path))
        #expect(!first.settled)
        let (_, relaunched) = try phone(vault, store: try PhoneStore(path: path))
        #expect(!relaunched.settled)
        // "Start without zones" (or "No zones to restore"), kept by the caller.
        let (_, chosen) = try phone(vault, store: try PhoneStore(path: path), noZones: true)
        #expect(chosen.settled)
    }

    /// N22 fix 3: saving a zone on a fresh install is not a choice. Its own write read back from the item is not an
    /// adoption either; only "Done adding zones" (or the other choices, kept by the caller) settles it.
    @Test func savingAZoneOnAFreshInstallDoesNotSettleUntilTheOwnerIsDone() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("trackex.sqlite").path
        let vault = MemoryVault()
        let (store, backup) = try phone(vault, store: try PhoneStore(path: path))
        try await store.zoneStore.save(backupZone("Work"))
        #expect(!backup.settled && vault.kept?.zones.count == 1)
        #expect(!backup.sync().settled)
        let (_, relaunched) = try phone(vault, store: try PhoneStore(path: path))
        #expect(!relaunched.settled)
        let (_, done) = try phone(vault, store: try PhoneStore(path: path), noZones: true)
        #expect(done.settled)
    }

    /// An adopted snapshot settles for good: the relaunch finds the same records here and in the item.
    @Test func anAdoptedSnapshotStaysSettledAfterARelaunch() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("trackex.sqlite").path
        let vault = MemoryVault(ZoneSnapshot(records: [ZoneRecord(zone: backupZone("Home"), version: 2, modifiedMs: 1)]))
        let (_, first) = try phone(vault, store: try PhoneStore(path: path))
        #expect(first.settled)
        let (_, relaunched) = try phone(vault, store: try PhoneStore(path: path))
        #expect(relaunched.settled)
    }

    /// N22 fix 3: edits run one at a time. A save that stalls in the Keychain and a later save of the same zone end
    /// with the later edit both in SQLite and in the item.
    @Test func twoOverlappingSavesKeepTheLaterEditInTheStoreAndTheItem() async throws {
        let vault = MemoryVault()
        let (store, _) = try phone(vault, store: try upgradedStore())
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
        let vault = MemoryVault()
        let a = backupZone("A"), b = backupZone("B", metresNorth: 600)
        let (store, backup) = try phone(vault)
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
        livingBackups.withLock { $0.append(backup) }
        let seen = PublishedZones()
        backup.onSettled { if let zones = try? store.zoneStore.snapshot().zones { seen.set(zones) } }
        backup.sync()
        #expect(!backup.settled && seen.value == nil)
        #expect(try store.zoneStore.snapshot().isEmpty)
        #expect(backup.sync().settled)
        #expect(seen.value == [home])
    }

    /// What a store write attempted from inside a stalled vault read did.
    private enum ProbeOutcome: Sendable, Equatable {
        /// The worker thread never ran: the machine was too busy, which says nothing about the writer.
        case neverStarted
        /// The worker ran and its write did not complete: it waited on the writer, which the stalled read holds.
        case blockedOnWriter
        case completed
    }

    /// Runs a store write on its own thread while the caller (the vault read) is stalled, and tells apart a
    /// worker that never started from one waiting on the writer. Both waits are bounds on a lost event, not
    /// budgets: a loaded machine delays "started", never turns it into "blocked".
    private static func probeWrite(_ store: PhoneStore, seconds: Double = 60) -> ProbeOutcome {
        let started = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        let thread = Thread {
            started.signal()
            try? store.writer.write { db in try db.execute(sql: "SELECT 1") }
            done.signal()
        }
        thread.start()
        guard started.wait(timeout: .now() + seconds) == .success else { return .neverStarted }
        return done.wait(timeout: .now() + seconds) == .success ? .completed : .blockedOnWriter
    }

    /// DEC-062 item 4: the Keychain is read and written outside the store's write transaction, so a Keychain
    /// stall never holds tracking writes. Ordering, not elapsed time: a write started while the read is stalled
    /// completes before the read is let go.
    @Test func keychainCallsRunOutsideTheStoreTransaction() async throws {
        let vault = MemoryVault()
        let (store, backup) = try phone(vault)
        let outcomes = Mutex<[ProbeOutcome]>([])
        let probe: @Sendable () -> Void = {
            let outcome = Self.probeWrite(store)
            outcomes.withLock { $0.append(outcome) }
        }
        vault.afterNextLoad(probe)
        try await store.zoneStore.save(backupZone("A"))
        #expect(outcomes.withLock { $0 } == [.completed], "save: a write completes while the vault read is stalled")
        vault.afterNextLoad(probe)
        backup.sync()
        #expect(outcomes.withLock { $0 } == [.completed, .completed], "sync: a write completes while the vault read is stalled")
    }
}

/// Waits for an event, not a time: the bound only turns a lost event into a failure that says what was missing.
private nonisolated(nonsending) func requireEvent(_ what: String, seconds: Double = 60, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
    try #require(condition(), "never happened: \(what)")
}
