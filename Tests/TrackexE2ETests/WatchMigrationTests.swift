import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexE2E
@testable import TrackexStore

@Suite struct WatchMigrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TRACKEX_TEST_HUB_BINARY"] != nil))
    func migratedCopyReplaysAndRecoversToTheHub() async throws {
        let binary = try #require(ProcessInfo.processInfo.environment["TRACKEX_TEST_HUB_BINARY"])
        // Not `$TMPDIR`: a shell without it set would fail here for a reason unrelated to the hub.
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("trackex-watch-migration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let original = work.appendingPathComponent("original")
        let restored = work.appendingPathComponent("restored")
        for directory in [original, restored] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let seed = work.appendingPathComponent("seed.sqlite")
        let deleted = Track.point(day: 1, index: 0, step: 20)
        let marker = Track.point(day: 2, index: 0, step: 20)
        try await seedDatabase(seed, marker: marker, deleted: deleted)
        // The writer is closed before these two independent pre-0022 copies are made.
        for directory in [original, restored] {
            try FileManager.default.copyItem(at: seed, to: directory.appendingPathComponent("phone.sqlite"))
        }
        let hub = try ScratchHub(binary: URL(fileURLWithPath: binary), directory: work.appendingPathComponent("hub"))
        try hub.start()
        defer { hub.stop() }
        let installs = [UUID(), UUID()]
        let fix = Track.point(day: 0, index: 0, step: 20, source: .watch)
        let collisionMs = Int64(fix.timestamp.timeIntervalSince1970 * 1000)
        var originalKeys: [[String]] = []
        for directory in [original, restored] {
            let phone = try Phone(directory: directory)
            _ = try await phone.client.pair(hub.invite(), deviceName: "migration fixture")
            try checkMigratedFixture(phone: phone, marker: marker)
            let localKeys = try await replay(phone: phone, hub: hub, deleted: deleted, installs: installs)
            if directory == original { originalKeys = localKeys } else { #expect(localKeys == originalKeys) }
        }
        let collisionKeys = try sqlite(hub.database, """
            SELECT device_id, COUNT(*) FROM points WHERE source = 'watch' AND ts_ms = \(collisionMs)
            GROUP BY device_id ORDER BY device_id
            """)
        #expect(collisionKeys == installs.map { [$0.uuidString, "1"] }.sorted { $0[0] < $1[0] })
        try await verifyIndependentRestore(hub, in: work, expected: originalKeys, deleted: deleted.day)
    }

    /// Exercise the ordinary backup command and a fresh data directory. A second
    /// phone replay against the original running hub cannot prove this path.
    private func verifyIndependentRestore(
        _ source: ScratchHub, in work: URL, expected: [[String]], deleted: LocalDay
    ) async throws {
        let backups = work.appendingPathComponent("backups")
        let files = FileManager.default
        try files.createDirectory(at: backups, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let path = try run(source.binary.path, ["--config", source.config.path, "backup", "--out", backups.path])
        let snapshot = URL(fileURLWithPath: path.trimmingCharacters(in: .whitespacesAndNewlines))
        source.stop()
        let keys = "SELECT device_id, ts_ms, source, day FROM points ORDER BY 1, 2, 3, 4"
        try #require(try sqlite(snapshot, "PRAGMA integrity_check") == [["ok"]])
        try #require(try sqlite(snapshot, keys) == expected)
        let restored = try ScratchHub(binary: source.binary, directory: work.appendingPathComponent("recovered-hub"))
        try files.copyItem(at: snapshot, to: restored.database)
        // A paired hub does not start without the certificate and key the phones pinned.
        let identity = ["trackex-hub-cert.pem", "trackex-hub-key.pem"]
        for name in identity {
            try files.copyItem(
                at: source.directory.appendingPathComponent("data/\(name)"),
                to: restored.directory.appendingPathComponent("data/\(name)"))
        }
        defer { restored.stop() }
        try restored.start()
        let reader = try Phone(directory: work.appendingPathComponent("fresh-reader"))
        _ = try await reader.client.pair(restored.invite(), deviceName: "recovery fixture")
        let counts = try await hubDayCounts(reader.client)
        #expect(counts == Dictionary(grouping: expected, by: { $0[3] }).mapValues { $0.count })
        #expect(counts[deleted.description] == nil)
        #expect(try sqlite(restored.database, keys) == expected)
        #expect(try sqlite(restored.database, "PRAGMA foreign_key_check").isEmpty)

        // The restored store also accepts new input and survives another restart.
        let newPoint = Track.point(day: 3, index: 0, step: 20)
        try #require(try await reader.record([newPoint]) == 1)
        await reader.outbox.flush(trigger: .relaunch)
        #expect(try await reader.outbox.status().pendingPoints == 0)
        restored.stop()
        try restored.start()
        var updated = counts
        updated[newPoint.day.description] = 1
        #expect(try await hubDayCounts(reader.client) == updated)
        #expect(try restored.storedPoints() == expected.count + 1)
    }

    private func seedDatabase(_ seed: URL, marker: Point, deleted: Point) async throws {
        let queue = try DatabaseQueue(path: seed.path)
        try Schema.migrator.migrate(queue, upTo: "0021-outbox-landing-window")
        try await queue.write { db in
            try db.execute(sql: """
                INSERT INTO point (id, t_ms, utc_offset_min, day, lat, lon, horizontal_accuracy, speed, course,
                    source, event, synthetic, break_before, keep)
                VALUES (1, ?, 120, ?, 46.5, 7.5, 5, 1, 0, 'phone', 'arrived', 0, 1, 1),
                       (2, ?, 120, ?, 46.5, 7.5, 5, 1, 0, 'phone', NULL, 0, 0, 0);
                INSERT INTO marker (point_id, event) VALUES (1, 'arrived');
                INSERT INTO outbox_operation (id, kind, state, created_ms) VALUES (1, 'batch', 'queued', 4);
                INSERT INTO pending_upload (point_id, batch_id) VALUES (1, 1), (2, 1);
                INSERT INTO zone (id, name, lat, lon, radius_m)
                    VALUES ('11111111-1111-4111-8111-111111111111', 'Away', 0, 0, 100);
                """, arguments: [Int64(marker.timestamp.timeIntervalSince1970 * 1000), marker.day.description,
                                 Int64(deleted.timestamp.timeIntervalSince1970 * 1000), deleted.day.description])
        }
        try await queue.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)") }
    }

    private func checkMigratedFixture(phone: Phone, marker: Point) throws {
        #expect(try sqlite(phone.database,
                           "SELECT COUNT(*) FROM grdb_migrations WHERE identifier = '0022-watch-point-identity'") == [["1"]])
        #expect(try sqlite(phone.database, "SELECT COUNT(*) FROM pragma_foreign_key_check") == [["0"]])
        #expect(try sqlite(phone.database, "SELECT day, source, break_before, keep FROM point WHERE id = 1") ==
                [[marker.day.description, "phone", "1", "1"]])
        #expect(try sqlite(phone.database,
                           "SELECT COUNT(*) FROM marker JOIN pending_upload USING(point_id) WHERE batch_id = 1") == [["1"]])
        #expect(try sqlite(phone.database, "SELECT COUNT(*) FROM pending_upload WHERE batch_id = 1") == [["2"]])
        #expect(try sqlite(phone.database, "SELECT state FROM outbox_operation WHERE id = 1") == [["queued"]])
        #expect(try sqlite(phone.database, "SELECT COUNT(*) FROM zone") == [["1"]])
    }

    private func replay(
        phone: Phone, hub: ScratchHub, deleted: Point, installs: [UUID]
    ) async throws -> [[String]] {
        var fix = Track.point(day: 0, index: 0, step: 20, source: .watch)
        let later = Track.point(day: 0, index: 1, step: 20, source: .watch)
        let collisionMs = Int64(fix.timestamp.timeIntervalSince1970 * 1000)
        await phone.outbox.flush(trigger: .relaunch)
        #expect(try sqlite(phone.database, "SELECT state FROM outbox_operation WHERE id = 1") == [["acknowledged"]])
        #expect(try sqlite(phone.database, "SELECT COUNT(*) FROM marker WHERE point_id = 1") == [["1"]])
        _ = try await phone.coordinator.delete(.day(deleted.day))
        await phone.outbox.flush(trigger: .relaunch)
        #expect(try sqlite(phone.database, "SELECT COUNT(*) FROM point WHERE day = '\(deleted.day)'") == [["0"]])
        #expect(try sqlite(hub.database, "SELECT COUNT(*) FROM points WHERE day = '\(deleted.day)'") == [["0"]])
        for install in installs {
            let origin = PointOrigin.watch(WatchBatchKey(installID: install, seq: 1))
            // Each Watch measures its own position.
            fix.latitude += 0.00001
            let receipt = try await phone.store.pointSink.commit([fix], origin: origin, endOfStream: true)
            #expect(receipt.stored == 1 && receipt.ackedSeq == 1)
            let replay = try await phone.store.pointSink.commit([fix], origin: origin, endOfStream: true)
            #expect(replay.repeatedBatch && replay.ackedSeq == 1)
        }
        await phone.outbox.flush(trigger: .relaunch)
        #expect(try sqlite(hub.database, "SELECT COUNT(*) FROM points WHERE source = 'watch' AND ts_ms = \(collisionMs)") == [["2"]])
        // Sequence 2 is new input after the first upgraded copy has already uploaded sequence 1.
        let next = PointOrigin.watch(WatchBatchKey(installID: installs[0], seq: 2))
        let laterReceipt = try await phone.store.pointSink.commit([later], origin: next, endOfStream: true)
        #expect(laterReceipt.stored == 1 && laterReceipt.ackedSeq == 2)
        #expect(try await phone.store.pointSink.commit([later], origin: next, endOfStream: true).repeatedBatch)
        await phone.outbox.flush(trigger: .relaunch)
        let status = try await phone.outbox.status()
        #expect(status.pendingPoints == 0 && status.queuedOperations == 0 && status.quarantinedOperations == 0)
        #expect(phone.hub.errors.isEmpty)
        let localKeys = try sqlite(phone.database, """
            SELECT COALESCE(watch_install, 'e2e-phone'), t_ms, source, day FROM point
            ORDER BY 1, 2, 3, 4
            """)
        let hubKeys = try sqlite(hub.database, "SELECT device_id, ts_ms, source, day FROM points ORDER BY 1, 2, 3, 4")
        #expect(localKeys == hubKeys)
        #expect(localKeys.count == 4)
        return localKeys
    }
}
