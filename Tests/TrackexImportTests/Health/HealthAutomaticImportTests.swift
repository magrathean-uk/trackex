import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

/// What the Import screen says about the imports Health starts by itself.
@Suite struct HealthAutomaticImportTests {
    private static let automatic = "New workout routes are added automatically in the background."

    @Test func aRunHeldBackNamesItsReasonInTheLogAndOnTheScreenUntilOneSucceeds() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute())
        let log = RecordingLog()
        let hold = Mutex<HealthImportHold?>(.hub(.hubTooOld))
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store), diagnostics: log, center: NotificationCenter(),
            heldBack: { hold.withLock { $0 } })
        var screen = HealthAutomaticImport()
        screen.delivers = true
        #expect(screen.footer(worked: true) == Self.automatic)

        let held = await coordinator.run(.backgroundDelivery)
        guard case let .deferred(report) = held else { Issue.record("not held back: \(held)"); return }
        #expect(report.hold == .hub(.hubTooOld))
        #expect(log.events.contains { $0.fields["error"] == .string("hub cannot undo imports") })
        #expect(!log.events.contains { $0.fields["error"] == .string("zones not restored") })
        screen.apply(held)
        #expect(screen.footer(worked: true)?.contains("Update the hub") == true)

        hold.withLock { $0 = nil }
        screen.apply(await coordinator.run(.backgroundDelivery))
        #expect(screen.problem == nil && screen.footer(worked: true) == Self.automatic)
    }

    @Test func aFailureStaysThroughALockedOrCancelledRun() {
        var screen = HealthAutomaticImport()
        screen.delivers = true
        screen.apply(.failed("Disk full.", HealthImportReport()))
        var cancelled = HealthImportReport()
        cancelled.cancelled = true
        screen.apply(.imported(cancelled))
        screen.apply(.deferred(HealthImportReport()))
        #expect(screen.footer(worked: true)?.hasSuffix("Disk full.") == true)
        screen.apply(.imported(HealthImportReport()))
        #expect(screen.problem == nil)
    }

    /// The screen promises routes in the background only while Health is asked to report them.
    @Test func theAutomaticImportIsClaimedOnlyWhileDeliveryIsRegistered() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth(failFirstRegistration: true)
        let log = RecordingLog()
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store), diagnostics: log, center: NotificationCenter())
        await coordinator.launch()
        #expect(await coordinator.deliversInBackground == false)
        var screen = HealthAutomaticImport()
        #expect(screen.footer(worked: true) == nil, "nothing is known yet")
        screen.delivers = false
        #expect(screen.footer(worked: true)?.contains("Import Health Routes Now") == true)
        #expect(screen.footer(worked: false) == nil)

        await coordinator.registerBackgroundDelivery()
        #expect(await coordinator.deliversInBackground == true)
        // A locked phone is a passing state; any other error ends the delivery. Both are in the log.
        let report = try #require(health.deliveryErrorHandler)
        report(.storeInaccessible, false)
        report(.readFailed("gone"), true)
        for _ in 0..<400 where await coordinator.deliversInBackground == true { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await coordinator.deliversInBackground == false)
        #expect(log.events.contains { $0.fields["stage"] == .string("observe") })
        await coordinator.registerBackgroundDelivery()
        #expect(health.registrations == 3)
    }

    @Test func launchRegistersDeliveryAndRetriesWhenProtectedDataReturns() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        let route = UUID()
        health.save(route, healthRoute())
        health.setLocked(true)
        let log = RecordingLog()
        let center = NotificationCenter()
        let state = HeldAnchorState(inner: store)
        let importer = HealthRouteImporter(
            source: health, state: state, sink: store.pointSink, utcOffsetMinutes: { _ in 60 })
        let coordinator = HealthImportCoordinator(
            source: health, importer: importer, diagnostics: log, center: center)
        let updates = UpdateLog()
        await coordinator.setProgressHandler { updates.add($0) }
        let first = await coordinator.launch()
        #expect(first == .deferred(HealthImportReport()) && health.registrations == 1)
        #expect(try await store.healthAnchor() == nil)
        #expect(log.events.contains { $0.fields["error"] != nil && $0.fields["result"] == .string("deferred") })

        health.setLocked(false)
        center.post(name: HealthImportCoordinator.protectedDataName, object: nil)
        let completed: () -> Bool = { updates.all.contains { $0.run == 2 && $0.finished } }
        try await until { state.entered }
        // Points and route record are in, the anchor write is held: the retry has not completed.
        #expect(try await store.pendingPoints().count == 6)
        #expect(!completed())
        state.release.open()
        try await until(completed)
        guard case let .imported(report)? = updates.all.last?.outcome else {
            Issue.record("the retry did not import")
            return
        }
        #expect(report.routesImported == 1 && report.stored == 6 && report.anchorAdvanced)
        #expect(try await store.isRouteImported(route))
        #expect(try await store.pendingPoints().count == 6)
        #expect(try await store.healthAnchor() == Data("1".utf8))
    }

    /// Polls `condition` by time (at most 10 s).
    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition(), "condition never held")
    }

    @Test func routesThatCouldNotBeReadAreCountedAndSayWhatHappensNext() {
        var report = HealthImportReport()
        #expect(HealthAutomaticImport.unreadableNote(report) == nil)
        report.routesUnreadable = 1
        report.routesToRetry = 1
        #expect(HealthAutomaticImport.unreadableNote(report)
            == "1 workout route could not be read from Health. The next import tries it again.")
        report.routesToRetry = 0
        #expect(HealthAutomaticImport.unreadableNote(report) == "1 workout route could not be read from Health and is left out.")
        report.routesUnreadable = 3
        report.routesToRetry = 1
        #expect(HealthAutomaticImport.unreadableNote(report)?.contains("2 of them are left out") == true)
    }

    @Test func theEndOfARunTellsImportedFromDeferredAndNotStarted() {
        var held = HealthImportReport()
        held.hold = .zones
        var stopped = HealthImportReport()
        stopped.cancelled = true
        #expect(HealthImportEnd(.imported(HealthImportReport())) == .imported)
        #expect(HealthImportEnd(.imported(stopped)) == .notStarted)
        #expect(HealthImportEnd(.deferred(HealthImportReport())) == .waitsForUnlock)
        #expect(HealthImportEnd(.deferred(held)) == .heldBack(.zones))
        #expect(HealthImportEnd(.failed("x", HealthImportReport())) == .failed)
    }
}

/// The phone store, holding each anchor write until `release` opens.
private final class HeldAnchorState: HealthImportStateStoring, @unchecked Sendable {
    private let inner: PhoneStore
    private let lock = NSLock()
    private var reached = false
    let release = Latch()
    var entered: Bool { lock.withLock { reached } }

    init(inner: PhoneStore) { self.inner = inner }

    func healthAnchor() async throws -> Data? { try await inner.healthAnchor() }
    func setHealthAnchor(_ anchor: Data) async throws {
        lock.withLock { reached = true }
        await release.wait()
        try await inner.setHealthAnchor(anchor)
    }
    func isRouteImported(_ uuid: UUID) async throws -> Bool { try await inner.isRouteImported(uuid) }
    func markRouteImported(_ uuid: UUID, source: PointSource) async throws {
        try await inner.markRouteImported(uuid, source: source)
    }
}
