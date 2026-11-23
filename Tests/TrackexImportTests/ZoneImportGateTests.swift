import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexImport

final class GateFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var value: Bool { lock.withLock { flag } }
    func set(_ value: Bool) { lock.withLock { flag = value } }
}

/// A vault that never held anything.
struct EmptyVault: ZoneSnapshotVault {
    func load() throws -> ZoneSnapshot? { nil }
    func save(_ snapshot: ZoneSnapshot) throws {}
}

/// The import gate (DEC-055): imports wait until the zones are settled.
@Suite struct ZoneImportGateTests {
    @Test(arguments: [
        (checked: false, settled: false, allowed: false, expected: ZoneImportGate.State.restoring),
        (checked: true, settled: false, allowed: false, expected: .notRestored),
        (checked: true, settled: true, allowed: false, expected: .settled),
        (checked: true, settled: false, allowed: true, expected: .settled)
    ])
    func gatePredicate(checked: Bool, settled: Bool, allowed: Bool, expected: ZoneImportGate.State) {
        #expect(ZoneImportGate.state(checked: checked, settled: settled, allowedWithoutZones: allowed) == expected)
    }

    private static func defaults() -> UserDefaults {
        let name = "trackex.tests.zonegate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// Over a real backup: not settled on a fresh store, "No zones to restore" settles it and is kept.
    @Test func aFreshStoreBlocksUntilConfirmedAndTheConfirmationIsKept() async throws {
        let store = try PhoneStore.inMemory()
        let defaults = Self.defaults()
        let make = {
            nonisolated(unsafe) let kept = defaults
            let backup = ZoneBackup(
                store: store, vault: EmptyVault(), noZonesConfirmed: { kept.bool(forKey: ZoneImportGate.noZonesKey) })
            let checked = GateFlag()
            let gate = ZoneImportGate(
                defaults: defaults, checked: { checked.value }, settled: { backup.settled },
                noZonesChosen: { backup.noZonesChosen() })
            return (backup, checked, gate)
        }
        let (backup, checked, gate) = make()
        #expect(await gate.state() == .restoring)
        backup.sync()
        checked.set(true)
        #expect(await gate.state() == .notRestored)
        gate.confirmNoZones()
        #expect(await gate.zonesSettled() && backup.settled)
        let (again, _, relaunched) = make()
        again.sync()
        #expect(await relaunched.zonesSettled())
    }

    @Test func importWithoutZonesOpensThisProcessOnly() async throws {
        let make = { ZoneImportGate(defaults: Self.defaults(), checked: { true }, settled: { false }) }
        let gate = make()
        gate.allowWithoutZones()
        #expect(await gate.zonesSettled())
        #expect(await make().state() == .notRestored)
    }

    @Test func addingAZoneSettlesTheGate() async throws {
        let store = try PhoneStore.inMemory()
        let backup = ZoneBackup(store: store, vault: EmptyVault())
        backup.attach()
        backup.sync()
        let gate = ZoneImportGate(defaults: Self.defaults(), checked: { true }, settled: { backup.settled })
        #expect(await gate.state() == .notRestored)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Z", circle: ZoneCircle(
            centre: Coordinate(latitude: 20, longitude: 40), radiusMetres: 100)))
        #expect(await gate.state() == .settled)
    }

    /// The coordinator reads the gate before `onStart`: a deferred confirmed run consumes nothing.
    @Test func aDeferredConfirmedRunNeverCallsOnStart() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute())
        let importer = makeImporter(health, store)
        let coordinator = HealthImportCoordinator(
            source: health, importer: importer, center: NotificationCenter(), zonesSettled: { false })
        let plan = try await importer.preview(with: store.pointSink)
        let started = GateFlag()
        let outcome = await coordinator.run(confirmed: plan, onStart: { started.set(true) })
        guard case .deferred = outcome else {
            Issue.record("a shut gate must defer")
            return
        }
        #expect(!started.value)
    }

    @Test func healthDefersWithoutMovingTheAnchorWhileTheGateIsShut() async throws {
        let store = try PhoneStore.inMemory()
        let health = FakeHealth()
        health.save(UUID(), healthRoute())
        let open = GateFlag()
        let coordinator = HealthImportCoordinator(
            source: health, importer: makeImporter(health, store), center: NotificationCenter(),
            zonesSettled: { open.value })
        guard case .deferred = await coordinator.run(.backgroundDelivery) else {
            Issue.record("a shut gate must defer")
            return
        }
        #expect(health.routeQueries == 0)
        #expect(try await store.healthAnchor() == nil)
        #expect(try await store.pendingPoints().isEmpty)
        open.set(true)
        guard case let .imported(report) = await coordinator.run(.backgroundDelivery) else {
            Issue.record("an open gate imports")
            return
        }
        #expect(report.routesImported == 1)
        #expect(try await store.healthAnchor() == Data("1".utf8))
    }
}
