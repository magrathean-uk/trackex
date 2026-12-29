import Foundation
import GRDB
import Synchronization
import Testing
import TrackexCore
@testable import TrackexStore

/// The reads of an import preview, and the one transaction of an import's points and line starts.
@Suite struct PreviewAdmissionTests {
    @Test func aPreviewReadsTheStoreOnlyForKeysItDoesNotHold() async throws {
        let clock = TestClock(Date(timeIntervalSince1970: noonDay1 + 86_400 * 3))
        let store = try PhoneStore.inMemory(clock: clock.function)
        let route = track(from: 0, count: 5, source: .gpx)
        let deleted = track(from: 86_400, count: 1, source: .gpx)
        _ = try await store.pointSink.commit([route[4]], origin: .gpx(routeID: "held"), endOfStream: true)
        _ = try await store.deleteLocally(.day(day2))
        let seen = Set((Array(route[0..<3]) + deleted).map { StoredPointKey($0) })
        let points = Array(route[0..<4]) + [route[3], route[4], route[4]] + deleted

        let reads = Mutex(0)
        try await store.writer.write { db in
            db.trace { event in
                if event.description.contains("SELECT 1 FROM point WHERE t_ms") { reads.withLock { $0 += 1 } }
            }
        }
        let preview = try await store.pointSink.preview(points, origin: .gpx(routeID: "a"), excluding: seen)
        try await store.writer.write { db in db.trace(options: []) }

        #expect(preview.keys == [StoredPointKey(route[3])])
        // A deletion comes before a duplicate, also for a key seen already.
        #expect(preview.receipt == PointSinkReceipt(stored: 1, droppedByTombstone: 1, duplicates: 6))
        // Once for the new key and twice for the stored one.
        #expect(reads.withLock { $0 } == 3)
    }

    /// Failing condition before: the preview counted a removed clock-ahead fix as one it would store.
    @Test(arguments: [false, true])
    func aPreviewCountsARemovedFixAsDeleted(byArea: Bool) async throws {
        let store = try PhoneStore.inMemory(clock: TestClock().function)
        let removed = makePoint(90, source: .watch)
        let area = ZoneCircle(centre: Coordinate(latitude: north(0), longitude: baseLon), radiusMetres: 50)
        _ = try await store.pointSink.commit([removed], origin: watchOrigin(1), endOfStream: true)
        _ = try await store.deleteLocally(byArea ? .area(area) : .day(day1))
        let origin = watchOrigin(1, install: UUID())
        let preview = try await store.pointSink.preview([removed], origin: origin)
        let commit = try await store.pointSink.commit([removed], origin: origin, endOfStream: true)
        #expect(preview.receipt.stored == 0 && preview.keys.isEmpty)
        #expect(preview.receipt.droppedByTombstone == 1 && commit.droppedByTombstone == 1)
    }

    /// Another install sends a stored fix and one an area delete removed: the preview counts what the commit does.
    @Test func aPreviewMatchesTheCommitForATwinBesideARemovedFix() async throws {
        let store = try PhoneStore.inMemory(clock: TestClock().function)
        let twin = makePoint(-60, source: .watch), removed = makePoint(-30, metresNorth: 500, source: .watch)
        _ = try await store.pointSink.commit([twin, removed], origin: watchOrigin(1), endOfStream: true)
        _ = try await store.deleteLocally(.area(ZoneCircle(centre: removed.coordinate, radiusMetres: 50)))
        let fresh = makePoint(60, metresNorth: 900, source: .watch)
        let origin = watchOrigin(1, install: UUID())
        let preview = try await store.pointSink.preview([twin, removed, fresh], origin: origin)
        let commit = try await store.pointSink.commit([twin, removed, fresh], origin: origin, endOfStream: true)
        #expect(preview.receipt.stored == 1 && commit.stored == 1)
        #expect(preview.receipt.duplicates == 1 && commit.duplicates == 1)
        #expect(preview.receipt.droppedByTombstone == 1 && commit.droppedByTombstone == 1)
        #expect(preview.keys.map(\.milliseconds) == [fresh.timestamp.storeMilliseconds])
    }

    /// The rows of the point table and the upload queue.
    private func contents(_ store: PhoneStore) async throws -> [String] {
        try await store.writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT p.t_ms, p.break_before, u.point_id IS NOT NULL AS pending
                FROM point p LEFT JOIN pending_upload u ON u.point_id = p.id ORDER BY p.t_ms
                """).map { "\($0["t_ms"] as Int64) \($0["break_before"] as Bool) \($0["pending"] as Bool)" }
        }
    }

    /// A store with one acknowledged import point at 700 s.
    private func acknowledged(fault: (@Sendable (StoreStep) throws -> Void)? = nil, at database: TempDatabase)
        async throws -> PhoneStore {
        do {
            let store = try database.open()
            _ = try await store.pointSink.commit([makePoint(700, source: .gpx)], origin: .gpx(routeID: "held"), endOfStream: true)
            let batch = try #require(try await store.formBatch())
            try await store.markInFlight(batch.id)
            try await store.acknowledgeBatch(batch.id)
            try store.close()
        }
        return try database.open(fault: fault)
    }

    private func importing(_ store: PhoneStore, rules: StoreRulesRevision?) async throws -> PointSinkReceipt {
        try await store.pointSink.commit(
            [makePoint(650, metresNorth: 5, source: .gpx)], origin: .gpx(routeID: "a"), endOfStream: true,
            startingLines: [makePoint(700).timestamp.storeMilliseconds], rules: rules)
    }

    @Test func pointsAndLineStartsAreWrittenTogether() async throws {
        let database = try TempDatabase()
        let store = try await acknowledged(at: database)
        let receipt = try await importing(store, rules: try await store.pointSink.rulesRevision())
        #expect(receipt.stored == 1)
        let at = { (seconds: TimeInterval) in makePoint(seconds).timestamp.storeMilliseconds }
        #expect(try await contents(store) == ["\(at(650)) false true", "\(at(700)) true true"])
    }

    @Test func staleRulesChangeNothing() async throws {
        let database = try TempDatabase()
        let store = try await acknowledged(at: database)
        let rules = try await store.pointSink.rulesRevision()
        _ = try await store.deleteLocally(.day(day2))
        let before = try await contents(store)
        await #expect(throws: StoreError.rulesChanged) { try await importing(store, rules: rules) }
        #expect(try await contents(store) == before)
    }

    /// A failure before the line start and one in it: neither the points nor the break stay.
    @Test(arguments: [StoreStep.filterStateWritten, nil])
    func anInterruptedImportChangesNothing(step: StoreStep?) async throws {
        let database = try TempDatabase()
        let probe = step.map(FaultProbe.init)
        let store = try await acknowledged(fault: probe?.hook, at: database)
        if step == nil {
            try await store.writer.write { db in
                try db.execute(sql: """
                    CREATE TEMP TRIGGER stop BEFORE UPDATE OF break_before ON point
                    BEGIN SELECT RAISE(ABORT, 'stopped'); END
                    """)
            }
        }
        let before = try await contents(store)
        await #expect(throws: (any Error).self) { try await importing(store, rules: nil) }
        #expect(probe?.didFire ?? true)
        #expect(try await contents(store) == before)
    }
}
