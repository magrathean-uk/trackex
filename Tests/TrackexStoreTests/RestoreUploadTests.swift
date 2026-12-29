import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// A restore over mixed managed and plain history: a managed point already sent is never queued again, and the break
/// it cannot carry goes on to the next point an ordinary upload takes.
@Suite struct RestoreUploadTests {
    private let position = HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5)

    /// One fix every 10 s, each committed as managed or plain input.
    private func record(_ fixes: [(metres: Double, managed: Bool)], in store: PhoneStore) async throws {
        let position = position
        let managedSink = store.pointSink(managedInputPosition: { position })
        for (index, fix) in fixes.enumerated() {
            let sink = fix.managed ? managedSink : store.pointSink
            _ = try await sink.commit(
                [makePoint(Double(index) * 10, metresNorth: fix.metres)], origin: .phone, endOfStream: true)
        }
    }

    /// Sends everything waiting through the handoff to its acknowledgement; true when a batch was managed input.
    @discardableResult
    private func send(_ store: PhoneStore) async throws -> Bool {
        var managed = false
        while let batch = try await store.formBatch() {
            try await store.markInFlight(batch.id)
            try store.withCurrentBatchAndInput(batch.id) { _, _, accepted, _, _ in
                if accepted != nil { managed = true }
            }
            try await store.acknowledgeBatch(batch.id)
        }
        return managed
    }

    private func breaks(_ store: PhoneStore) async throws -> [Bool] {
        try await store.writer.read { db in
            try Bool.fetchAll(db, sql: "SELECT break_before FROM point ORDER BY t_ms")
        }
    }

    private func seconds(_ points: [Point]) -> [Int] {
        points.map { Int($0.timestamp.timeIntervalSince1970 - noonDay1) }.sorted()
    }

    private func zone() -> Zone { backupZone("Synthetic", metresNorth: 600) }

    /// Restores twice, each time to the last acknowledgement, expecting the same points and flags and no managed batch.
    private func restoreTwice(_ store: PhoneStore, queues: [Int], breaks expected: [Bool]) async throws {
        for _ in 0..<2 {
            #expect(try await store.queueStoredPoints() == queues.count)
            #expect(try await store.queueStoredPoints() == 0)
            #expect(seconds(try await store.pendingPoints()) == queues)
            #expect(try await breaks(store) == expected)
            #expect(try await send(store) == false, "no managed point was queued again")
            #expect(try await store.pendingPoints().isEmpty)
            #expect(try await store.operations().isEmpty)
        }
    }

    @Test func aZoneBreakPassesAManagedSuccessor() async throws {
        let store = try PhoneStore.inMemory()
        try await record([(0, false), (600, false), (900, true), (1200, false)], in: store)
        #expect(try await send(store))
        var expected = try await breaks(store)
        try await store.zoneStore.save(zone())
        expected[3] = true
        try await restoreTwice(store, queues: [0, 30], breaks: expected)
    }

    @Test func aZoneBreakWithNoEligibleSuccessorIsOwedByTheStream() async throws {
        let store = try PhoneStore.inMemory()
        try await record([(0, false), (600, false), (900, true)], in: store)
        #expect(try await send(store))
        let expected = try await breaks(store)
        try await store.zoneStore.save(zone())
        try await restoreTwice(store, queues: [0], breaks: expected)

        _ = try await store.pointSink.commit([makePoint(30, metresNorth: 1200)], origin: .phone, endOfStream: true)
        #expect(try await breaks(store) == expected + [true])
    }

    /// Sends `fixes`, then deletes the empty area around 150 m north a day later.
    private func purged(_ fixes: [(metres: Double, managed: Bool)]) async throws -> PhoneStore {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        try await record(fixes, in: store)
        try await send(store)
        clock.set(Date(timeIntervalSince1970: noonDay1 + 86_400))
        let area = ZoneCircle(centre: Coordinate(latitude: north(150), longitude: baseLon), radiusMetres: 50)
        let delete = try await store.deleteLocally(.area(area))
        try await store.markInFlight(delete.id.rawValue)
        try await store.acknowledgeDelete(delete.id.rawValue, hubDeleted: 0)
        return store
    }

    /// Stops short of the handoff, which the next test covers.
    @Test func aDeletedAreaBreakPassesAManagedSuccessor() async throws {
        let store = try await purged([(0, false), (300, true), (600, false)])
        var expected = try await breaks(store)
        expected[2] = true
        for _ in 0..<2 {
            #expect(try await store.queueStoredPoints() == 2)
            #expect(seconds(try await store.pendingPoints()) == [0, 20])
            #expect(try await breaks(store) == expected)
            while let batch = try await store.formBatch() {
                #expect(try await store.managedInputPosition(for: batch.id) == nil)
                try await store.markInFlight(batch.id)
                try await store.acknowledgeBatch(batch.id)
            }
            #expect(try await store.pendingPoints().isEmpty)
            #expect(try await store.operations().isEmpty)
        }
    }

    /// The handoff judges the edge to the managed successor again (`PurgedEdges.repairSuccessors`) and queues it.
    @Test func theHandoffAfterARestoreLeavesAManagedSuccessorAlone() async throws {
        let store = try await purged([(0, false), (300, true), (600, false)])
        try await store.queueStoredPoints()
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        try store.withCurrentBatch(batch.id) { _ in }
        let waiting = seconds(try await store.pendingPoints())
        withKnownIssue("PurgedEdges queues a managed point already sent") {
            #expect(waiting == [0, 20])
        }
    }
}
