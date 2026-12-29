import Foundation
import GRDB
import Testing
import TrackexCore
@testable import TrackexStore

/// Which point carries a break when the one that should was already sent as managed input, or when its accuracy
/// reaches into a zone.
@Suite struct ManagedCarrierTests {
    private let position = HubRecoveryPosition(identity: "test-hub", generation: 1, revision: 5)
    private let install = watchInstall.uuidString

    private func watch(_ seconds: TimeInterval, _ metres: Double) -> Point {
        makePoint(seconds, metresNorth: metres, source: .watch)
    }

    /// Other installs of the Watch. A stream that changes between managed and plain input gets a break at commit, which
    /// would hide whether a repair forwarded one.
    private let second = UUID()
    private let third = UUID()

    /// One Watch batch of one fix, as managed or plain input.
    private func record(
        _ point: Point, seq: Int = 1, install: UUID = watchInstall, managed: Bool = false, in store: PhoneStore
    ) async throws {
        let position = position
        let sink = managed ? store.pointSink(managedInputPosition: { position }) : store.pointSink
        _ = try await sink.commit([point], origin: watchOrigin(seq, install: install), endOfStream: true)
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

    private func pendingSeconds(_ store: PhoneStore) async throws -> [Int] {
        seconds(try await store.pendingPoints())
    }

    private func recordGap(after second: TimeInterval, _ store: PhoneStore) async throws -> Bool {
        let after = makePoint(second).timestamp.storeMilliseconds
        let install = install
        return try await store.writer.write { db in
            try WatchPrivacyGapRows.record(install: install, after: after, db)
        }
    }

    private func gapSeconds(_ store: PhoneStore) async throws -> [Int] {
        let times = try await store.writer.read { db in
            try Int64.fetchAll(db, sql: "SELECT after_ms FROM watch_privacy_gap ORDER BY after_ms")
        }
        return times.map { Int(Double($0) / 1000 - noonDay1) }
    }

    @Test func aGapCarrierPassesAnAcknowledgedManagedSuccessor() async throws {
        let store = try PhoneStore.inMemory()
        try await record(watch(20, 200), seq: 1, managed: true, in: store)
        try await record(watch(30, 300), seq: 2, in: store)
        try await send(store)

        #expect(try await recordGap(after: 10, store))
        #expect(try await pendingSeconds(store) == [30])
    }

    @Test func aGapWaitsForTheNextPointThatCanCarryIt() async throws {
        let store = try PhoneStore.inMemory()
        try await record(watch(20, 200), seq: 1, managed: true, in: store)
        try await send(store)

        #expect(try await recordGap(after: 10, store) == false)
        #expect(try await store.pendingPoints().isEmpty)

        try await record(watch(30, 300), seq: 2, in: store)
        let batch = try #require(try await store.formBatch())
        let gaps = try await store.watchPrivacyGapsForBatch(batch.id)
        #expect(gaps.map(\.afterMilliseconds) == [makePoint(10).timestamp.storeMilliseconds])
    }

    @Test func aPendingManagedSuccessorStaysTheCarrier() async throws {
        let store = try PhoneStore.inMemory()
        try await record(watch(20, 200), seq: 1, managed: true, in: store)

        #expect(try await recordGap(after: 10, store) == false, "it is waiting already")
        #expect(try await pendingSeconds(store) == [20])
        let batch = try #require(try await store.formBatch())
        #expect(try await store.managedInputPosition(for: batch.id) == position)
    }

    /// Sends a managed fix 300 m north and any plain one of another install, then deletes the empty area around
    /// 150 m north a day later.
    private func purged(plain: Point? = nil) async throws -> PhoneStore {
        let clock = TestClock()
        let store = try PhoneStore.inMemory(clock: clock.function)
        try await record(watch(10, 300), managed: true, in: store)
        if let plain { try await record(plain, install: second, in: store) }
        try await send(store)
        clock.set(Date(timeIntervalSince1970: noonDay1 + 86_400))
        let area = ZoneCircle(centre: Coordinate(latitude: north(150), longitude: baseLon), radiusMetres: 50)
        let delete = try await store.deleteLocally(.area(area))
        try await store.markInFlight(delete.id.rawValue)
        try await store.acknowledgeDelete(delete.id.rawValue, hubDeleted: 0)
        return store
    }

    /// A late fix lies across the deleted area from a managed one: the next fix within the segment gap takes the
    /// break. Past the gap the route is cut already.
    @Test(arguments: [20, 700])
    func aLateEdgeForwardsItsBreakWithinTheSegmentGap(later: Int) async throws {
        let store = try await purged(plain: watch(TimeInterval(later), 600))
        try await record(watch(0, 0), install: third, in: store)

        #expect(try await pendingSeconds(store) == (later == 20 ? [0, 20] : [0]))
        let broken = try await store.pendingPoints().filter(\.breakBefore)
        #expect(seconds(broken) == (later == 20 ? [20] : []))
        #expect(try await gapSeconds(store).isEmpty)
    }

    /// The gap row outlasts the filter state the delivery saves after the repair.
    @Test func aLateEdgeWithNoCarrierKeepsItsBreakForTheNextFix() async throws {
        let store = try await purged()
        try await record(watch(0, 0), install: third, in: store)
        #expect(try await pendingSeconds(store) == [0])
        #expect(try await gapSeconds(store) == [10])

        try await record(watch(20, 320), seq: 2, managed: true, in: store)
        let pending = try await store.pendingPoints()
        #expect(seconds(pending) == [0, 20])
        #expect(seconds(pending.filter(\.breakBefore)) == [20])
    }

    @Test func aZoneWritePassesItsBreakOverAnAcknowledgedManagedPoint() async throws {
        let store = try PhoneStore.inMemory()
        try await record(watch(20, 900), managed: true, in: store)
        try await record(watch(30, 1200), install: second, in: store)
        try await send(store)
        try await record(watch(10, 600), install: third, in: store)

        try await store.zoneStore.save(backupZone("Synthetic", metresNorth: 600))
        let pending = try await store.pendingPoints()
        #expect(seconds(pending) == [30])
        #expect(pending.map(\.breakBefore) == [true])
    }

    /// 730 m north is 30 m outside the zone's rim, so a 50 m accuracy reaches into it.
    private func uncertain(_ seconds: TimeInterval, source: PointSource) -> Point {
        var point = makePoint(seconds, metresNorth: 730, source: source)
        point.horizontalAccuracy = 50
        return point
    }

    @Test func aGapCarrierPassesAPointThatMayBeInsideAZone() async throws {
        let store = try PhoneStore.inMemory()
        try await record(uncertain(20, source: .watch), seq: 1, in: store)
        try await record(watch(30, 1000), seq: 2, in: store)
        try await send(store)
        try await store.zoneStore.save(backupZone("Synthetic", metresNorth: 600))

        #expect(try await recordGap(after: 10, store))
        #expect(try await pendingSeconds(store) == [30])
    }

    @Test func aRestoreLeavesOutAPointThatMayBeInsideAZone() async throws {
        let store = try PhoneStore.inMemory()
        for point in [makePoint(0), uncertain(100, source: .phone), makePoint(200, metresNorth: 1000)] {
            _ = try await store.pointSink.commit([point], origin: .phone, endOfStream: true)
        }
        try await send(store)
        try await store.zoneStore.save(backupZone("Synthetic", metresNorth: 600))

        #expect(try await store.queueStoredPoints() == 2)
        let pending = try await store.pendingPoints()
        #expect(seconds(pending) == [0, 200])
        #expect(seconds(pending.filter(\.breakBefore)) == [200])
    }

    @Test func aHandoffWithdrawsAPointThatMayBeInsideAZone() async throws {
        let store = try PhoneStore.inMemory()
        for point in [makePoint(0), uncertain(100, source: .phone)] {
            _ = try await store.pointSink.commit([point], origin: .phone, endOfStream: true)
        }
        try await store.zoneStore.save(backupZone("Synthetic", metresNorth: 600))
        let batch = try #require(try await store.formBatch())
        try await store.markInFlight(batch.id)

        #expect(seconds(try store.withCurrentBatch(batch.id) { $0 }) == [0])
    }
}
