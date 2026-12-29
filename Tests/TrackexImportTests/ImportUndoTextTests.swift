import Foundation
import Testing
import TrackexCore
import TrackexImport
import TrackexStore

@Suite("Import undo wording and guard (#309)")
struct ImportUndoTextTests {
    private func run(_ id: Int64 = 1, count: Int = 12, hub: ImportRun.HubUndo? = nil, kept: Int = 0) -> ImportRun {
        let day = LocalDay("2026-03-01")!
        return ImportRun(
            id: id, source: .gpx, title: "Run \(id).gpx", created: Date(timeIntervalSince1970: 1_700_000_000),
            firstDay: day, lastDay: day, pointCount: count, undone: hub == nil ? nil : Date(), hubUndo: hub, hubKept: kept)
    }

    @Test func confirmationNamesRunCountAndPossibleRetention() {
        let r = run(count: 12)
        #expect(ImportUndoText.confirmationTitle(r) == "Undo Run 1.gpx?")
        let message = ImportUndoText.confirmationMessage(r)
        #expect(message.contains("12 points"))
        #expect(message.contains("may keep"))
        #expect(message.contains("refuse"))
        #expect(!message.contains("and from the hub."))
    }

    @Test func onePointUsesSingularCopy() {
        let message = ImportUndoText.confirmationMessage(run(count: 1))
        #expect(message.contains("the 1 point this import added"))
        #expect(message.contains("remove it"))
        #expect(!message.contains("1 points"))
        #expect(ImportUndoText.keptText(1).hasPrefix("1 point also"))
    }

    @Test func standingRunHasNoUndoState() {
        #expect(ImportUndoText.state(for: run()) == nil)
    }

    @Test func offlineUndoIsLocalSuccessWithPendingHub() throws {
        let state = try #require(ImportUndoText.state(for: run(hub: .pending)))
        #expect(state.word == "Pending")
        #expect(state.text.hasPrefix("Removed from this iPhone."))
        #expect(state.text.contains("has not confirmed"))
        #expect(!state.text.contains("has been asked"), "an unsent request has not reached the hub")
    }

    @Test func laterOutcomesReplaceThePendingMessage() throws {
        let full = try #require(ImportUndoText.state(for: run(hub: .done)))
        #expect(full.text == "Removed from this iPhone and the hub.")
        let kept = try #require(ImportUndoText.state(for: run(hub: .done, kept: 3)))
        #expect(kept.text.contains("3 points also belong"))
        #expect(!kept.text.contains("and the hub."))
        let refused = try #require(ImportUndoText.state(for: run(hub: .refused("blocked"))))
        #expect(refused.tone == .danger)
        #expect(refused.text.contains("refused (blocked)"))
        #expect(refused.text.contains("not fully confirmed"))
        #expect(!refused.text.contains("still holds"))
    }

    /// A partly acknowledged undo reads as `.refused` too, so no state may say the hub holds every point.
    @Test func unconfirmedRemovalNeverClaimsWhatTheHubHolds() throws {
        for code in ["invalid_request", "history_recovery_changed"] {
            let state = try #require(ImportUndoText.state(for: run(hub: .refused(code), kept: 3)))
            #expect(state.word == "Unconfirmed")
            #expect(state.text.hasPrefix("Removed from this iPhone."))
            #expect(state.text.contains("not fully confirmed"))
            #expect(!state.text.contains("still holds") && !state.text.contains("iPhone only"))
        }
        let changed = try #require(ImportUndoText.state(for: run(hub: .refused("history_recovery_changed"))))
        #expect(changed.text.contains("history changed"))
        #expect(!changed.text.contains("refused"))
    }

    /// Only a run known to have been cut off says so, and what to do. A GPX retry may leave the run marked (#77).
    @Test func aRunCutOffSaysWhatAddsTheRest() {
        var cut = run()
        #expect(ImportUndoText.incompleteText(for: cut, importing: false) == nil, "an older run is unknown, not incomplete")
        cut.completion = .unfinished
        #expect(ImportUndoText.incompleteText(for: cut, importing: false)
            == "Incomplete: choose the same file again to add missing points. This note may stay.")
        #expect(ImportUndoText.incompleteText(for: cut, importing: true) == nil, "it may still be going in")
        cut.source = .health
        #expect(ImportUndoText.incompleteText(for: cut, importing: false)
            == "Incomplete: the next Health import adds the rest.")
        cut.undone = Date()
        #expect(ImportUndoText.incompleteText(for: cut, importing: false) == nil)
        cut.undone = nil
        cut.completion = .finished(Date())
        #expect(ImportUndoText.incompleteText(for: cut, importing: false) == nil)
    }

    @Test func inFlightShowsOnlyRemoving() throws {
        let state = try #require(ImportUndoText.state(for: run(), inFlight: true))
        #expect(state.word == "Removing")
    }

    @Test func secondTapDoesNotStartAndNotesStayWithTheirRun() {
        var guardState = ImportUndoGuard()
        let first = guardState.begin(1)
        let again = guardState.begin(1)
        let other = guardState.begin(2)
        #expect(first)
        #expect(!again)
        #expect(other)
        guardState.finish(1, note: ImportUndoText.failure(run(1), "disk full."))
        #expect(guardState.note(for: 1)?.contains("Run 1.gpx") == true)
        #expect(guardState.note(for: 2) == nil)
        #expect(!guardState.isUndoing(1))
        #expect(guardState.isUndoing(2))
        // A failure leaves the run recoverable: it can start again and the old note clears.
        let retry = guardState.begin(1)
        #expect(retry)
        #expect(guardState.note(for: 1) == nil)
    }
}
