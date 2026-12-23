import Foundation
import Testing
import TrackexCore
import TrackexStore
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
        #expect(model.offer == nil, "no place is covered that was not before")
    }

    /// The points in the added ring are only hidden, so a wider circle asks the question a new zone asks.
    @Test func enlargingASavedZoneAsksAboutThePointsInTheNewCircle() async {
        let zone = Zone(id: UUID(), name: "Home", circle: ZoneCircle(centre: here, radiusMetres: 200))
        let model = ZoneEditorModel(store: FakeZones([zone]), deletions: NoDeletions())
        model.beginEdit(zone)
        model.setRadius(100)
        await model.saveDraft()
        #expect(model.offer == nil, "a smaller circle hides nothing new")
        model.beginEdit(zone)
        model.setRadius(400)
        await model.saveDraft()
        #expect(model.offer?.outcome == .offered && model.offer?.circle.radiusMetres == 400)
    }

    @Test func aRetryThatRemovesTheZoneClearsTheErrorAndSoDoesOpeningAnother() async {
        let zone = Zone(id: UUID(), name: "Home", circle: ZoneCircle(centre: here, radiusMetres: 200))
        let store = StubbornZones()
        let model = ZoneEditorModel(store: store, deletions: NoDeletions())
        await model.delete(zone)
        #expect(model.errorMessage != nil)
        model.beginEdit(zone)
        #expect(model.errorMessage == nil)
        model.cancelDraft()
        await model.delete(zone)
        #expect(model.errorMessage != nil)
        store.failRemovals = false
        await model.delete(zone)
        #expect(model.errorMessage == nil)
    }

    @Test func aRefusedZoneOverTheLimitSaysSoAndKeepsTheDraft() async {
        let store = StubbornZones()
        store.full = true
        let model = ZoneEditorModel(store: store, deletions: NoDeletions())
        model.beginNew(at: here)
        await model.saveDraft()
        #expect(model.errorMessage == ZoneEditorModel.limitMessage)
        #expect(model.saveStatus == .idle && model.draft != nil && model.offer == nil)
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

/// Refuses to remove a zone while `failRemovals` is set, and to save one while `full` is.
private final class StubbornZones: ZoneStoring, @unchecked Sendable {
    var failRemovals = true
    var full = false

    func zones() async throws -> [Zone] { [] }
    func save(_ zone: Zone) async throws { if full { throw ZoneLimitReached() } }
    func remove(id: UUID) async throws { if failRemovals { throw HubError.unreachable } }
    func updates() -> AsyncStream<[Zone]> { AsyncStream { $0.finish() } }
}
