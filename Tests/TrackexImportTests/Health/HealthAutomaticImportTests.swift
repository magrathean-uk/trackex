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
