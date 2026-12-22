import Testing
@testable import TrackexCore

@Suite struct ZoneDraftRulesTests {
    @Test func noDraftOpensANewZone() {
        #expect(ZoneDraftPlacement.decide(hasDraft: false, isNewDraft: false, firstSavePending: false) == .openNew)
    }

    @Test func aNewDraftOnlyMovesItsCentre() {
        #expect(ZoneDraftPlacement.decide(hasDraft: true, isNewDraft: true, firstSavePending: false) == .moveCentre)
    }

    @Test func aSavedZoneBeingEditedIsProtectedAndTheOwnerIsTold() {
        let placement = ZoneDraftPlacement.decide(hasDraft: true, isNewDraft: false, firstSavePending: false)
        #expect(placement == .refuse(.savedZoneOpen))
        #expect(ZoneDraftPlacement.Refusal.savedZoneOpen.message == "Save or cancel this zone before adding another.")
    }

    @Test func aPendingFirstSaveRefusesEveryPlacement() {
        #expect(ZoneDraftPlacement.decide(hasDraft: true, isNewDraft: true, firstSavePending: true) == .refuse(.savePending))
        #expect(ZoneDraftPlacement.decide(hasDraft: false, isNewDraft: false, firstSavePending: true) == .refuse(.savePending))
    }

    @Test func aWriteInFlightTurnsOffCancelDeleteAndASecondSave() {
        #expect(!ZoneSaveStatus.saving.allowsCancel && !ZoneSaveStatus.saving.allowsDelete && !ZoneSaveStatus.saving.allowsSave)
        #expect(ZoneSaveStatus.saving.saveTitle == "Saving")
        #expect(ZoneSaveStatus.saving.note(isNewZone: true)?.contains("cannot be cancelled") == true)
        #expect(ZoneSaveStatus.idle.allowsCancel && ZoneSaveStatus.idle.note(isNewZone: true) == nil)
    }

    @Test func aFailureKeepsTheDraftAndOffersAnotherTry() {
        let failed = ZoneSaveStatus.failed
        #expect(failed.allowsSave && failed.allowsCancel)
        #expect(failed.saveTitle == "Try Saving Again")
        #expect(failed.note(isNewZone: false)?.contains("Your changes are kept") == true)
    }
}
