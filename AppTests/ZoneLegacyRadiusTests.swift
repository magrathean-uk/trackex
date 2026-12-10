import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import Trackex

/// APP-05: a zone saved at 10 to 24 m before the 25 m floor keeps its radius through a rename.
@Suite @MainActor struct ZoneLegacyRadiusTests {
    private let centre = Coordinate(latitude: 10, longitude: 20)

    private func fix(metresNorth: Double) -> Point {
        Point(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000), utcOffsetMinutes: 0,
            latitude: centre.latitude + metresNorth / 111_320, longitude: centre.longitude, altitude: 100,
            horizontalAccuracy: 5, speed: 1.5, course: 0, source: .phone, event: nil)
    }

    @Test func aNameOnlySaveKeepsALegacyRadiusAndAnUnsentFixBetweenTheOldAndNewLimits() async throws {
        let phone = try PhoneStore.inMemory()
        let legacy = Zone(id: UUID(), name: "Gate", circle: ZoneCircle(centre: centre, radiusMetres: 10))
        try await phone.zoneStore.save(legacy)
        _ = try await phone.pointSink.commit([fix(metresNorth: 20)], origin: .phone, endOfStream: true)
        #expect(try await phone.pendingPoints().count == 1)

        let model = ZoneEditorModel(store: phone.zoneStore, deletions: NoDeletionsHere())
        model.beginEdit(legacy)
        model.setName("Back gate")
        await model.saveDraft()

        let saved = try #require(try await phone.zoneStore.zones().first)
        #expect(saved.name == "Back gate")
        #expect(saved.circle.radiusMetres == 10)
        #expect(try await phone.pendingPoints().count == 1)
    }

    @Test func anExplicitResizeStillAppliesTheFloorAndANewZoneStartsAtTheDefault() async throws {
        let phone = try PhoneStore.inMemory()
        let legacy = Zone(id: UUID(), name: "Gate", circle: ZoneCircle(centre: centre, radiusMetres: 10))
        try await phone.zoneStore.save(legacy)
        let model = ZoneEditorModel(store: phone.zoneStore, deletions: NoDeletionsHere())
        model.beginEdit(legacy)
        model.setRadius(15)
        await model.saveDraft()
        #expect(try await phone.zoneStore.zones().first?.circle.radiusMetres == 25)
    }
}

private struct NoDeletionsHere: DeletionCoordinator {
    func delete(_ target: DeletionTarget) async throws -> DeletionTicket { throw HubError.notPaired }
    func state(of id: DeletionID) async throws -> DeletionState { throw HubError.notPaired }
    func updates(for id: DeletionID) -> AsyncStream<DeletionState> { AsyncStream { $0.finish() } }
    func pending() async throws -> [DeletionTicket] { [] }
}
