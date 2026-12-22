import Foundation
import Testing
import TrackexCore
@testable import Trackex

/// #310: the zone editor keeps a new draft when its centre moves, protects a saved zone from replacement, keeps a
/// failed save for another try and keeps a purge result across leaving and returning.
@Suite @MainActor struct ZoneDraftTests {
    private let here = Coordinate(latitude: 10, longitude: 20)

    /// #310: a long press on a new draft moves only its centre; a saved zone being edited is not replaced.
    @Test func movingANewDraftKeepsItsNameAndRadius() {
        let model = ZoneEditorModel(store: FakeZones(), deletions: NoDeletions())
        model.beginNew(at: here)
        model.setName("Garden")
        model.setRadius(400)
        let id = model.draft?.id
        let moved = Coordinate(latitude: 11, longitude: 21)
        model.beginNew(at: moved)
        #expect(model.draft?.name == "Garden" && model.draft?.circle.radiusMetres == 400)
        #expect(model.draft?.circle.centre == moved && model.draft?.id == id)
    }

    @Test func aRefusedPlacementOnASavedZoneSaysWhy() {
        let zone = Zone(id: UUID(), name: "Home", circle: ZoneCircle(centre: here, radiusMetres: 200))
        let model = ZoneEditorModel(store: FakeZones([zone]), deletions: NoDeletions())
        model.beginEdit(zone)
        model.beginNew(at: Coordinate(latitude: 11, longitude: 21))
        #expect(model.draft == zone)
        #expect(model.notice == ZoneDraftPlacement.Refusal.savedZoneOpen.message)
    }

    @Test func aFailedSaveKeepsTheDraftAndOffersAnotherTry() async {
        let store = FakeZones()
        store.failSaves = true
        let model = ZoneEditorModel(store: store, deletions: NoDeletions())
        model.beginNew(at: here)
        model.setName("Garden")
        await model.saveDraft()
        #expect(model.draft?.name == "Garden" && model.saveStatus == .failed)
        store.failSaves = false
        await model.saveDraft()
        #expect(model.draft == nil && model.saveStatus == .idle)
    }

    @Test func aRenameAloneKeepsAnOlderSmallRadius() async throws {
        let zone = Zone(id: UUID(), name: "Home", circle: ZoneCircle(centre: here, radiusMetres: 15))
        let store = FakeZones([zone])
        let model = ZoneEditorModel(store: store, deletions: NoDeletions())
        model.beginEdit(zone)
        model.setName("Flat")
        await model.saveDraft()
        #expect(try await store.zones().first?.circle.radiusMetres == 15)
    }

    /// A purge that is still pending is found again by a new editor sharing the keeper (leaving and returning).
    @Test func aPendingPurgeSurvivesLeavingAndReturning() async throws {
        let keeper = PurgeOfferKeeper()
        let first = ZoneEditorModel(store: FakeZones(), deletions: NoDeletions(), keeper: keeper)
        first.beginNew(at: here)
        await first.saveDraft()
        keeper.offer?.outcome = .failed
        let second = ZoneEditorModel(store: FakeZones(), deletions: NoDeletions(), keeper: keeper)
        #expect(second.offer?.outcome == .failed)
        #expect(second.offer?.id == first.offer?.id)
    }
}
