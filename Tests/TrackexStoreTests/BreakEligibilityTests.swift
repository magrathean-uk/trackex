import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// Every request for a break, whichever path asks, queues only a point that may be sent (#185).
@Suite struct BreakEligibilityTests {
    private let position = HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5)
    /// Other installs of the Watch, so that no change between managed and plain input adds a break at commit.
    private let second = UUID()
    private let third = UUID()

    private func watch(
        _ seconds: TimeInterval, _ metres: Double, install: UUID = watchInstall, managed: Bool = false,
        in store: PhoneStore
    ) async throws {
        let position = position
        let sink = managed ? store.pointSink(managedInputPosition: { position }) : store.pointSink
        _ = try await sink.commit(
            [makePoint(seconds, metresNorth: metres, source: .watch)],
            origin: watchOrigin(1, install: install), endOfStream: true)
    }

    /// 730 m north is 30 m outside the rim of `zone`, so a 50 m accuracy reaches into it.
    private func uncertain(_ seconds: TimeInterval) -> Point {
        var point = makePoint(seconds, metresNorth: 730)
        point.horizontalAccuracy = 50
        return point
    }

    private func zone() -> Zone { backupZone("Synthetic", metresNorth: 600) }

    private func commit(_ points: [Point], _ store: PhoneStore) async throws {
        _ = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)
    }

    private func send(_ store: PhoneStore) async throws {
        while let batch = try await store.formBatch() {
            try await store.markInFlight(batch.id)
            try store.withCurrentBatchAndInput(batch.id) { _, _, _, _, _ in }
            try await store.acknowledgeBatch(batch.id)
        }
    }

    private func seconds(_ points: [Point]) -> [Int] {
        points.map { Int($0.timestamp.timeIntervalSince1970 - noonDay1) }.sorted()
    }

    /// The times of the stored points that have a break.
    private func broken(_ store: PhoneStore) async throws -> [Int] {
        let times = try await store.writer.read { db in
            try Int64.fetchAll(db, sql: "SELECT t_ms FROM point WHERE break_before = 1 ORDER BY t_ms")
        }
        return times.map { Int(Double($0) / 1000 - noonDay1) }
    }

    /// Failing condition before: the acknowledged managed fix was queued, and the next fix got no break.
    @Test func aLineStartOnAnAcknowledgedManagedPointPassesOn() async throws {
        let store = try PhoneStore.inMemory()
        try await watch(10, 300, managed: true, in: store)
        try await watch(20, 320, install: second, in: store)
        try await send(store)

        try await store.pointSink.startLines(of: .watch, at: [makePoint(10).timestamp.storeMilliseconds])
        #expect(seconds(try await store.pendingPoints()) == [20])
        #expect(try await broken(store) == [20])
    }

    /// Failing condition before: a late repeat of the Watch batch queued the acknowledged managed fix.
    @Test func aLateWatchRepeatPassesAManagedPoint() async throws {
        let store = try PhoneStore.inMemory()
        try await watch(10, 300, managed: true, in: store)
        try await watch(20, 320, install: second, in: store)
        try await send(store)

        var repeated = makePoint(10, metresNorth: 300, source: .watch)
        repeated.breakBefore = true
        #expect(try await store.pointSink.commit([repeated], origin: watchOrigin(1), endOfStream: true).repeatedBatch)
        #expect(seconds(try await store.pendingPoints()) == [20])
        #expect(try await broken(store) == [20])
    }

    /// Failing condition before: a phone fix sent before the zone was saved was queued again.
    @Test func aBreakQueuesNoAcknowledgedPointAZoneWithholds() async throws {
        let store = try PhoneStore.inMemory()
        try await commit([uncertain(10), makePoint(20, metresNorth: 1000)], store)
        try await send(store)
        try await store.zoneStore.save(zone())

        try await store.pointSink.startLines(of: .phone, at: [makePoint(10).timestamp.storeMilliseconds])
        #expect(seconds(try await store.pendingPoints()) == [20])
        #expect(try await broken(store) == [20])
    }

    /// Failing condition before: the waiting fix got no break, so once the zone was gone it went out joined to the
    /// point before it.
    @Test func aWaitingUncertainPointKeepsItsBreakWhenTheZoneIsRemoved() async throws {
        let store = try PhoneStore.inMemory()
        try await commit([uncertain(10), makePoint(20, metresNorth: 1000)], store)
        let saved = zone()
        try await store.zoneStore.save(saved)
        try await store.writer.write { db in
            let id = try #require(try Int64.fetchOne(db, sql: "SELECT id FROM point ORDER BY t_ms"))
            try PhoneStore.markRouteBreak(id, zones: ZoneSet(circles: [saved.circle]), db)
        }
        #expect(try await broken(store) == [10, 20])

        try await store.zoneStore.remove(id: saved.id)
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        let sent = try store.withCurrentBatch(batch.id) { $0 }
        #expect(seconds(sent.filter(\.breakBefore)) == [10, 20])
    }

    /// Failing condition before: the zone write gave the break to the uncertain fix only, and none to the clear one.
    @Test func aZoneWriteBreaksAWaitingUncertainPointAndTheNextClearOne() async throws {
        let store = try PhoneStore.inMemory()
        try await commit([makePoint(0, metresNorth: 600), uncertain(10), makePoint(20, metresNorth: 1000)], store)
        try await store.zoneStore.save(zone())

        #expect(seconds(try await store.pendingPoints()) == [10, 20])
        #expect(try await broken(store) == [10, 20])
    }

    /// Failing condition before: the zone write queued the acknowledged uncertain fix to carry the break.
    @Test func aZoneWriteQueuesNoAcknowledgedUncertainPoint() async throws {
        let store = try PhoneStore.inMemory()
        try await commit([uncertain(10)], store)
        try await send(store)
        try await commit([makePoint(0, metresNorth: 600), makePoint(20, metresNorth: 1000)], store)

        try await store.zoneStore.save(zone())
        #expect(seconds(try await store.pendingPoints()) == [20])
        #expect(try await broken(store) == [20])
    }

    /// Failing condition before: the handoff walked on through the later history and queued the point at 110 s.
    @Test func aHandoffStopsOnceItsWithdrawnPointHasACarrier() async throws {
        let store = try PhoneStore.inMemory()
        try await commit([uncertain(100), makePoint(110, metresNorth: 1000)], store)
        try await send(store)
        try await commit([uncertain(0), makePoint(10, metresNorth: 1000)], store)
        try await store.zoneStore.save(zone())

        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)
        // The break moves the fix out of the batch in flight, to go again in the next one.
        #expect(try store.withCurrentBatch(batch.id) { $0 }.isEmpty)
        #expect(seconds(try await store.pendingPoints()) == [10])
        #expect(try await broken(store) == [10])
    }

    /// The removed fix was never sent, so the next fix owes a break. It is managed and already sent: the one after it
    /// takes the break, in the delete's own transaction.
    /// Failing condition before: the delete queued the managed fix.
    @Test func anInterruptedAreaDeletePassesItsBreakOverAManagedPointOnRetry() async throws {
        let database = try TempDatabase()
        let area = ZoneCircle(centre: Coordinate(latitude: north(150), longitude: baseLon), radiusMetres: 50)
        let probe = FaultProbe(.matchingPointsDeleted)
        do {
            let store = try database.open(fault: probe.hook)
            try await watch(10, 300, managed: true, in: store)
            try await watch(20, 320, install: second, in: store)
            try await send(store)
            try await watch(0, 150, install: third, in: store)
            await #expect(throws: InjectedAbort.self) { try await store.deleteLocally(.area(area)) }
            #expect(probe.didFire)
            #expect(seconds(try await store.pendingPoints()) == [0])
            #expect(try await broken(store).isEmpty)
            try store.close()
        }
        let store = try database.open()
        _ = try await store.deleteLocally(.area(area))
        #expect(seconds(try await store.pendingPoints()) == [20])
        #expect(try await broken(store) == [20])
    }
}
