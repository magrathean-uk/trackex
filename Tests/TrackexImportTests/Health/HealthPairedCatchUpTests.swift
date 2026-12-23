import Foundation
import Testing
import TrackexCore
@testable import TrackexImport
import TrackexStore

/// Review round 3: a launch catch-up deferred while no hub was paired runs once a hub is paired, through the same
/// gates, when Health importing was already confirmed; otherwise nothing runs.
@Suite struct HealthPairedCatchUpTests {
    private func rig(paired: @escaping @Sendable () -> Bool) throws -> (PhoneStore, HealthImportCoordinator) {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute())
        let importer = HealthRouteImporter(
            source: health, state: store, sink: store.pointSink, utcOffsetMinutes: { _ in 0 }, requestUpload: {})
        let coordinator = HealthImportCoordinator(
            source: health, importer: importer, center: NotificationCenter(), heldBack: { paired() ? nil : .hub(.notPaired) })
        return (store, coordinator)
    }

    @Test func pairingRunsTheDeferredCatchUpWhenHealthWasConfirmed() async throws {
        let paired = PairedFlag()
        let (store, coordinator) = try rig(paired: { paired.value })
        guard case .deferred = await coordinator.run(.launch) else {
            Issue.record("not deferred while unpaired")
            return
        }
        #expect(try await store.pendingPoints().isEmpty)

        paired.value = true
        let outcome = await coordinator.hubPaired(healthConfirmed: true)
        guard case .imported(let report)? = outcome else {
            Issue.record("no run after pairing: \(String(describing: outcome))")
            return
        }
        #expect(report.routesImported == 1)
        #expect(try await store.pendingPoints().count == 6)
    }

    @Test func pairingRunsNothingBeforeHealthIsConfirmed() async throws {
        let (store, coordinator) = try rig(paired: { true })
        #expect(await coordinator.hubPaired(healthConfirmed: false) == nil)
        #expect(try await store.pendingPoints().isEmpty)
    }
}

private final class PairedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}
