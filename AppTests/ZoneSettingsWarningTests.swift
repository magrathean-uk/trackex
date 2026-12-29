import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
@testable import Trackex

private final class ItemVault: ZoneSnapshotVault, Sendable {
    private let item: Mutex<ZoneSnapshot?>

    init(_ snapshot: ZoneSnapshot?) { item = Mutex(snapshot) }

    func put(_ snapshot: ZoneSnapshot) { item.withLock { $0 = snapshot } }
    func load() throws -> ZoneSnapshot? { item.withLock { $0 } }
    func save(_ snapshot: ZoneSnapshot) throws { put(snapshot) }
}

/// #184: the Settings Zones row warns a phone that already records while the backup is refused. Synthetic
/// positions only.
@Suite @MainActor struct ZoneSettingsWarningTests {
    private func records(_ indices: Range<Int>) -> [ZoneRecord] {
        indices.map { index in
            let circle = ZoneCircle(centre: Coordinate(latitude: Double(index) * 0.01, longitude: 0), radiusMetres: 100)
            return ZoneRecord(zone: Zone(id: UUID(), name: "Z\(index)", circle: circle), version: 1, modifiedMs: 1)
        }
    }

    @Test func theRowWarnsWhileTheBackupIsOverTheLimitAndStopsOnceItMerges() throws {
        let over = records(0..<ZoneLimitReached.maximum + 1)
        let vault = ItemVault(ZoneSnapshot(records: over))
        let backup = ZoneBackup(store: try PhoneStore.inMemory(), vault: vault)
        backup.sync()

        let refusal = try #require(backup.status.refusal)
        #expect(ZonesRowWarning.text(refusal, settled: true) == ZoneRestoreText.refusalDetail(refusal, settled: true))
        // Before the start choice the restore card under the row says it, with the choices.
        #expect(ZonesRowWarning.text(refusal, settled: false) == nil)

        let extra = try #require(over.last)
        let removed = ZoneRecord.tombstone(id: extra.id, version: 2, modifiedMs: 2)
        vault.put(ZoneSnapshot(records: Array(over.dropLast()) + [removed]))
        backup.sync()
        #expect(ZonesRowWarning.text(backup.status.refusal, settled: true) == nil)
        #expect(backup.status.zoneCount == ZoneLimitReached.maximum)
    }

    @Test func aBackupWithinTheLimitShowsNoWarning() throws {
        let backup = ZoneBackup(store: try PhoneStore.inMemory(), vault: ItemVault(ZoneSnapshot(records: records(0..<2))))
        backup.sync()
        #expect(backup.settled)
        #expect(ZonesRowWarning.text(backup.status.refusal, settled: backup.settled) == nil)
    }
}
