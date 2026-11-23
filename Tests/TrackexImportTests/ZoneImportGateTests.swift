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

/// The import gate (DEC-055): imports wait until the zones are settled.
@Suite struct ZoneImportGateTests {
    @Test(arguments: [
        (finished: false, revision: 3, count: 2, confirmed: true, expected: ZoneImportGate.State.restoring),
        (finished: true, revision: 0, count: 0, confirmed: false, expected: .notRestored),
        (finished: true, revision: 1, count: 0, confirmed: false, expected: .settled),
        (finished: true, revision: 0, count: 1, confirmed: false, expected: .settled),
        (finished: true, revision: 0, count: 0, confirmed: true, expected: .settled)
    ])
    func gatePredicate(finished: Bool, revision: Int, count: Int, confirmed: Bool, expected: ZoneImportGate.State) {
        #expect(ZoneImportGate.state(
            restoreFinished: finished, revision: revision, zoneCount: count, noZonesConfirmed: confirmed) == expected)
    }

    private static func defaults() -> UserDefaults {
        let name = "trackex.tests.zonegate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func aFreshStoreBlocksUntilConfirmedAndTheConfirmationIsKept() async throws {
        let store = try PhoneStore.inMemory()
        let defaults = Self.defaults()
        let finished = GateFlag()
        let make = {
            ZoneImportGate(defaults: defaults, restoreFinished: { finished.value }, zones: {
                (revision: try store.zoneStore.revision(), count: try await store.zoneStore.zones().count)
            })
        }
        let gate = make()
        #expect(await gate.state() == .restoring)
        finished.set(true)
        #expect(await gate.state() == .notRestored)
        gate.confirmNoZones()
        #expect(await gate.zonesSettled())
        #expect(await make().zonesSettled())
    }

    @Test func importWithoutZonesOpensThisProcessOnly() async throws {
        let store = try PhoneStore.inMemory()
        let defaults = Self.defaults()
        let make = {
            ZoneImportGate(defaults: defaults, restoreFinished: { true }, zones: {
                (revision: try store.zoneStore.revision(), count: try await store.zoneStore.zones().count)
            })
        }
        let gate = make()
        gate.allowWithoutZones()
        #expect(await gate.zonesSettled())
        #expect(await make().state() == .notRestored)
    }

    @Test func addingAZoneSettlesTheGate() async throws {
        let store = try PhoneStore.inMemory()
        let gate = ZoneImportGate(defaults: Self.defaults(), restoreFinished: { true }, zones: {
            (revision: try store.zoneStore.revision(), count: try await store.zoneStore.zones().count)
        })
        #expect(await gate.state() == .notRestored)
        try await store.zoneStore.save(Zone(id: UUID(), name: "Z", circle: ZoneCircle(
            centre: Coordinate(latitude: 20, longitude: 40), radiusMetres: 100)))
        #expect(await gate.state() == .settled)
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
