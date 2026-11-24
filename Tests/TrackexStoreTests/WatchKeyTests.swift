import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// #16: two watch installs' fixes at one millisecond are both kept and uploaded under their own installs.
@Suite struct WatchKeyTests {
    let otherInstall = UUID(uuidString: "0B7E4C21-9A3F-4D10-8E52-6C1D2E3F4A50")!

    @Test func sameTimeFixesFromTwoWatchInstallsAreBothKeptOnceEach() async throws {
        let store = try PhoneStore.inMemory()
        let sink = store.pointSink
        let mine = track(from: 0, count: 3, source: .watch)
        // The other install's fixes share every timestamp but lie elsewhere.
        let theirs = track(from: 0, count: 3, startMetres: 2000, source: .watch)
        #expect(try await sink.commit(mine, origin: watchOrigin(1), endOfStream: true).stored == 3)
        #expect(try await sink.commit(theirs, origin: watchOrigin(1, install: otherInstall), endOfStream: true).stored == 3)
        #expect(try store.rowCount("point") == 6)

        // A replay of either install's fixes in a later batch adds nothing.
        let replayMine = try await sink.commit(mine, origin: watchOrigin(2), endOfStream: true)
        let replayTheirs = try await sink.commit(theirs, origin: watchOrigin(2, install: otherInstall), endOfStream: true)
        #expect(replayMine.stored == 0)
        #expect(replayTheirs.stored == 0)
        #expect(try store.rowCount("point") == 6)

        // The batch carries each fix under its own install.
        let batch = try #require(try await store.formBatch())
        let upload = try await store.batchUpload(batch.id)
        let identity = UploadIdentity(install: "phone", watchInstalls: upload.watchInstalls)
        let byInstall = Dictionary(grouping: upload.points, by: identity.deviceID(for:))
        #expect(byInstall[watchInstall.uuidString]?.map(\.latitude) == mine.map(\.latitude))
        #expect(byInstall[otherInstall.uuidString]?.map(\.latitude) == theirs.map(\.latitude))
    }

    @Test func aWatchPointStoredWithoutAnInstallStillBlocksTheSameFix() async throws {
        let db = try TempDatabase()
        let fix = track(from: 0, count: 1, source: .watch)[0]
        do {
            let queue = try DatabaseQueue(path: db.path)
            try Schema.migrator.migrate(queue, upTo: "0018-point-watch-install")
            try await queue.write { db in
                // A watch point stored before DEC-059 (no install), with a marker and a pending row, and a higher
                // AUTOINCREMENT mark left by a deleted point.
                try db.execute(sql: """
                    INSERT INTO point (id, t_ms, utc_offset_min, day, lat, lon, altitude, horizontal_accuracy, speed,
                                       course, source, event, synthetic, break_before, keep)
                    VALUES (5, ?, 0, ?, ?, ?, 100, 5, 1.5, 0, 'watch', 'arrived', 0, 0, 0);
                    INSERT INTO marker (point_id, event) VALUES (5, 'arrived');
                    INSERT INTO pending_upload (point_id, batch_id) VALUES (5, NULL);
                    UPDATE sqlite_sequence SET seq = 9 WHERE name = 'point';
                    """, arguments: [fix.timestamp.storeMilliseconds, fix.day.description, fix.latitude, fix.longitude])
            }
        }
        let store = try db.open()
        #expect(try store.appliedMigrations() == Schema.migrationIdentifiers)
        #expect(try store.rowCount("marker") == 1)
        #expect(try store.rowCount("pending_upload") == 1)
        let replay = try await store.pointSink.commit([fix], origin: watchOrigin(1), endOfStream: true)
        #expect(replay.stored == 0)
        #expect(try store.rowCount("point") == 1)
        // Ids continue above the old high-water mark.
        _ = try await store.pointSink.commit(track(from: 600, count: 1), origin: .phone, endOfStream: true)
        let queue = try DatabaseQueue(path: db.path)
        let ids = try await queue.read { db in try Int64.fetchAll(db, sql: "SELECT id FROM point ORDER BY id") }
        #expect(ids == [5, 10])
    }
}
