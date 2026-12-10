import Foundation
import Testing
import TrackexCore
@testable import Trackex

/// APP-11: "Add Zone Here" opens a draft only over a resolved start position or a map the owner has moved, never
/// over the placeholder camera at 0 N 0 E; a late fallback does not reframe a zone being edited.
@Suite @MainActor struct ZoneAddHereTests {
    private let placeholder = Coordinate(latitude: 0, longitude: 0)
    private let real = Coordinate(latitude: 47.5, longitude: 19.04)

    private func target(
        start: Coordinate? = nil, underCross: Coordinate? = nil, centre: Coordinate? = nil,
        moved: Bool = false, resolved: Bool = false
    ) -> Coordinate? {
        ZoneEditorView.addZoneHereTarget(
            start: start, underCross: underCross, centre: centre, movedByOwner: moved, fallbackResolved: resolved)
    }

    @Test func thePlaceholderMapDoesNotOpenADraft() {
        #expect(target(underCross: placeholder, centre: placeholder) == nil)
        #expect(!ZoneEditorView.canAddZoneHere(start: nil, centre: placeholder, movedByOwner: false, fallbackResolved: false))
    }

    @Test func aResolvedStartAFinishedFallbackOrAMovedMapOpensADraftThere() {
        #expect(target(start: real, underCross: real) == real)
        #expect(target(underCross: real, resolved: true) == real)
        #expect(target(underCross: real, centre: real, moved: true) == real)
    }

    @Test func aFallbackThatArrivesAfterADraftOrSelectionStartedIsDiscarded() {
        #expect(ZoneEditorView.acceptsLateFallback(draftOpen: false, selected: false, movedByOwner: false))
        #expect(!ZoneEditorView.acceptsLateFallback(draftOpen: true, selected: false, movedByOwner: false))
        #expect(!ZoneEditorView.acceptsLateFallback(draftOpen: false, selected: true, movedByOwner: false))
        #expect(!ZoneEditorView.acceptsLateFallback(draftOpen: false, selected: false, movedByOwner: true))
    }
}
