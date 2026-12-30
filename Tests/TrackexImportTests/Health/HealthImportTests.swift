import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

final class UploadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var count: Int { lock.withLock { calls } }
    func add() { lock.withLock { calls += 1 } }
}

@Suite struct HealthImportTests {
    @Test func firstRunImportsEveryPointAsHealthAndAdvancesTheAnchor() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute())
        let report = try await makeImporter(health, store).run()
        let points = try await store.pendingPoints()
        #expect(report.routesImported == 1 && report.stored == 6 && report.anchorAdvanced)
        #expect(points.count == 6 && points.allSatisfy { $0.source == .health })
        let p = try #require(points.min { $0.timestamp < $1.timestamp })
        #expect(p.speed == 2 && p.course == 90 && p.horizontalAccuracy == 5 && p.altitude == 12)
        #expect(p.utcOffsetMinutes == 60 && p.breakBefore)
        #expect(try await store.healthAnchor() == Data("1".utf8))
    }

    @Test func anInaccessibleStoreKeepsTheAnchorAndLosesNothingWhenItOpens() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute())
        _ = try await makeImporter(health, store).run()
        health.save(UUID(), healthRoute(lat: 21, start: healthStart.addingTimeInterval(86_400)))
        health.setLocked(true)
        await #expect(throws: HealthImportError.storeInaccessible) { try await makeImporter(health, store).run() }
        #expect(try await store.healthAnchor() == Data("1".utf8))
        #expect(try await store.pendingPoints().count == 6)
        health.setLocked(false)
        let report = try await makeImporter(health, store).run()
        #expect(report.routesImported == 1)
        #expect(try await store.healthAnchor() == Data("2".utf8))
        #expect(try await store.pendingPoints().count == 12)
    }

    @Test func aCrashAfterCommitBeforeTheAnchorLeavesNoSecondCopy() async throws {
        let dir = try TempDirectory()
        defer { withExtendedLifetime(dir) {} }
        let path = dir.url.appendingPathComponent("phone.sqlite").path
        let health = FakeHealth()
        let id = UUID()
        health.save(id, healthRoute())
        // Points committed, then the app ends: the route is not recorded and the old anchor stays.
        let before = try PhoneStore(path: path)
        try await before.setHealthAnchor(Data("0".utf8))
        let points = HealthRouteImporter.mapped(healthRoute(), offset: { _ in 60 })
        _ = try await before.pointSink.commit(points, origin: .health(routeID: id.uuidString), endOfStream: true)
        try before.close()

        let store = try PhoneStore(path: path)
        let report = try await makeImporter(health, store).run()
        #expect(report.routesImported == 1 && report.stored == 0 && report.duplicates == 6 && report.anchorAdvanced)
        #expect(try await store.pendingPoints().count == 6)
        #expect(try await store.isRouteImported(id))
        #expect(try await store.healthAnchor() == Data("1".utf8))
        let next = try await makeImporter(health, store).run()
        #expect(next.routesSeen == 0 && health.pointReads == [id])
    }

    @Test func unknownValuesStayUnknown() {
        let raw = [HealthRoutePoint(timestamp: healthStart, latitude: 1, longitude: 2, speed: -1.0, course: -1)]
        let p = HealthRouteImporter.mapped(raw, offset: { _ in 0 })[0]
        #expect(p.speed < 0 && p.course < 0 && p.horizontalAccuracy < 0 && p.altitude == nil)
    }

    @Test func impossibleAndPoorFixesAreSkippedAndCounted() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        var route = healthRoute()
        route[1].horizontalAccuracy = 250
        route[2].latitude = 95
        route[3].timestamp = Date(timeIntervalSince1970: 0)
        route[4].course = 400
        route[4].speed = .infinity
        health.save(UUID(), route)
        let report = try await makeImporter(health, store).run()
        #expect(report.pointsRead == 3 && report.stored == 3 && report.skipped == 3)
        let points = try await store.pendingPoints().sorted { $0.timestamp < $1.timestamp }
        #expect(points.map(\.breakBefore) == [true, false, false])
        // Kept fixes are routes 0, 4 and 5; route 4 had a course and a speed that cannot be right.
        #expect(points[1].course == -1 && points[1].speed == -1)
    }

    @Test func aRouteOfOnlyImpossibleFixesIsStillRecordedAsImported() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        let id = UUID()
        health.save(id, [HealthRoutePoint(timestamp: healthStart, latitude: 99, longitude: 0)])
        let report = try await makeImporter(health, store).run()
        #expect(report.routesImported == 1 && report.stored == 0 && report.skipped == 1)
        #expect(try await store.isRouteImported(id))
    }

    @Test func uploadIsRequestedOncePerRunThatStoredPoints() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute())
        health.save(UUID(), healthRoute(lat: 21, start: healthStart.addingTimeInterval(86_400)))
        let calls = UploadCounter()
        let importer = HealthRouteImporter(
            source: health, state: store, sink: store.pointSink, utcOffsetMinutes: { _ in 0 },
            requestUpload: { calls.add() })
        _ = try await importer.run()
        #expect(calls.count == 1)
        _ = try await importer.run()
        #expect(calls.count == 1)
    }
}

@Suite struct HealthRepeatTests {
    @Test func importingTwiceAddsNoCopyAndNothingInsideTheZone() async throws {
        let store = try PhoneStore.inMemory()
        // The zone is in the middle of the walk, so points survive on both sides of it.
        let zone = ZoneCircle(centre: Coordinate(latitude: 20, longitude: 40.002), radiusMetres: 50)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Test", circle: zone))
        let health = FakeHealth()
        health.save(UUID(), healthRoute(count: 40))
        let first = try await makeImporter(health, store).run()
        let afterFirst = try await store.pendingPoints()
        #expect(first.droppedInZone > 0 && first.stored > 0)
        // Every raw point outside the zone, and the synthetic points on its rim.
        #expect(first.stored == afterFirst.count && first.stored >= 40 - first.droppedInZone)
        #expect(afterFirst.count { $0.breakBefore } == 2)
        #expect(afterFirst.allSatisfy { !ZoneSet(circles: [zone]).contains($0) })

        // A record that has lost the route's UUID, over the same points: every one is read and offered again.
        let forgotten = try PhoneStore.inMemory()
        let replay = HealthRouteImporter(
            source: health, state: forgotten, sink: store.pointSink, utcOffsetMinutes: { _ in 60 })
        let second = try await replay.run()
        #expect(second.routesImported == 1 && second.pointsRead == 40 && health.pointReads.count == 2)
        #expect(second.stored == 0 && second.droppedInZone == first.droppedInZone)
        // At least every raw point outside the zone is recognised again (a rim point need not be drawn twice).
        #expect(second.duplicates >= 40 - first.droppedInZone && second.duplicates <= first.stored)
        #expect(try await store.pendingPoints() == afterFirst)
    }
}

@Suite struct HealthCoordinatorTests {
    @Test func aBackgroundDeliveryImportsAndThenCompletes() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        let log = RecordingLog()
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store), diagnostics: log, center: NotificationCenter())
        await coordinator.launch()
        health.save(UUID(), healthRoute())
        let handler = try #require(health.deliveryHandler)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            handler { done.resume() }
        }
        #expect(try await store.pendingPoints().count == 6)
        #expect(log.events.contains {
            $0.kind == .launch && $0.fields["reason"] == .string("health-background-delivery")
        })
    }

    /// R1-ALERTS: a Health delivery can be the only wake a running app gets; the shell checks Location on it.
    @Test func aBackgroundDeliveryWakesTheShellOnceAndOtherTriggersDoNot() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        let wakes = WakeCount()
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store), center: NotificationCenter(),
            wake: { wakes.add() })
        await coordinator.launch()
        await coordinator.run(.manual)
        #expect(wakes.value == 0)
        let handler = try #require(health.deliveryHandler)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            handler { done.resume() }
        }
        #expect(wakes.value == 1)
    }

    /// R1-ALERTS round 4: a Health-only wake with a fast import and a slow Location check reports
    /// completion only after the check, so iOS cannot suspend the app before it finishes.
    @Test func aBackgroundDeliveryReportsCompletionOnlyAfterTheLocationCheck() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        let check = SlowCheck()
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store), center: NotificationCenter(),
            wake: { await check.run() })
        await coordinator.launch()
        let handler = try #require(health.deliveryHandler)
        let finished = SlowCheck.Flag()
        handler { finished.set() }
        try await waitUntil { check.started }
        // The import is done long before this; completion still waits for the check.
        try await Task.sleep(for: .milliseconds(200))
        #expect(!finished.isSet)
        check.finish()
        try await waitUntil { finished.isSet }
    }

    /// A Location check that never returns does not hold the delivery past `wakeLimit`.
    @Test func aStuckLocationCheckDoesNotHoldTheDeliveryPastItsLimit() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        let check = SlowCheck()
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store), center: NotificationCenter(),
            wake: { await check.run() }, wakeLimit: .milliseconds(100))
        await coordinator.launch()
        let handler = try #require(health.deliveryHandler)
        let finished = SlowCheck.Flag()
        let start = ContinuousClock.now
        handler { finished.set() }
        try await waitUntil { finished.isSet }
        #expect(start.duration(to: .now) < .seconds(2))
        #expect(!check.done)
        check.finish()
    }

    /// Polls `condition` by time (at most 10 s), not by yield count.
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("condition never held")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

final class WakeCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

/// A Location check that runs until `finish()`.
final class SlowCheck: @unchecked Sendable {
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var isStarted = false
    private var finished = false
    private var completed = false
    var started: Bool { lock.withLock { isStarted } }
    var done: Bool { lock.withLock { completed } }

    func run() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                isStarted = true
                if finished { return true }
                waiter = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
        lock.withLock { completed = true }
    }

    func finish() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            finished = true
            defer { waiter = nil }
            return waiter
        }
        waiting?.resume()
    }
}
