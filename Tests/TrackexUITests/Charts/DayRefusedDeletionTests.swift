import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// A day whose deletion was set aside is gone from the phone and unconfirmed on the hub: the Day offers a new, confirmed
/// delete.
@MainActor
@Suite("Day refused deletion")
struct DayRefusedDeletionTests {
    private let day = LocalDay("2026-11-13")!
    private let refusal = DeletionState.quarantined(localDeleted: 11, errorCode: "bad_request")

    private func ticket(_ day: LocalDay) -> DeletionTicket {
        DeletionTicket(id: DeletionID(rawValue: 7), target: .day(day), localDeleted: 11)
    }

    @Test func aRefusedDayCanBeAskedForAgainAndOnlyAYesDeletes() async {
        let deletions = ChartsDeletions(script: [.pending(localDeleted: 11), refusal])
        let model = DayModel(day: day, history: ChartsHistory(points: ChartsFixture.steady), deletions: deletions)
        await model.load()
        await model.confirmDelete()?.value
        #expect(model.deletion == .refused)
        #expect(model.dayIsGone && model.canDelete && !model.canExport)

        // The question alone changes nothing, and the text behind it still says the deletion is unconfirmed.
        model.askToDelete()
        #expect(model.deletion == .confirming)
        #expect(model.deletionBanner == "Removed from this iPhone. The hub has not confirmed the deletion.")
        model.cancelDelete()
        #expect(model.deletion == .refused && model.canDelete)
        #expect(await deletions.targets.count == 1)

        model.askToDelete()
        await deletions.setScript([.pending(localDeleted: 0), .confirmed(localDeleted: 0, hubDeleted: 11)])
        await model.confirmDelete()?.value
        #expect(await deletions.targets == [.day(day), .day(day)])
        #expect(model.deletion == .confirmed && !model.canDelete)
    }

    /// Once asked for again the day waits for the hub as after any deletion, and a phone that could not store the new
    /// request leaves it to be asked for once more.
    @Test func theSecondDeletionIsAskedForOnce() async {
        let deletions = ChartsDeletions(script: [refusal])
        let model = DayModel(day: day, history: ChartsHistory(points: ChartsFixture.steady), deletions: deletions)
        await model.load()
        await model.confirmDelete()?.value
        await deletions.setFailDelete(true)
        await model.confirmDelete()?.value
        #expect(model.deletionBanner?.hasPrefix("The day could not be deleted") == true)
        #expect(model.canDelete)
        await deletions.setFailDelete(false)
        await deletions.setScript([.pending(localDeleted: 0)])
        await model.confirmDelete()?.value
        #expect(model.deletion == .pending && !model.canDelete)
        #expect(model.confirmDelete() == nil)
    }

    @Test(arguments: [false, true])
    func aDayOpenedAfterItsRefusalOffersTheDelete(unreadable: Bool) async {
        let history = ChartsHistory(points: [])
        await history.setFailing(unreadable)
        let deletions = ChartsDeletions(script: [.pending(localDeleted: 0)])
        await deletions.setRefused([ticket(day)])
        let model = DayModel(day: day, history: history, deletions: deletions)
        await model.load()
        #expect(model.deletion == .refused && model.dayIsGone && model.phase == .ready)
        #expect(model.canDelete)
        #expect(model.deletionBanner == "Removed from this iPhone. The hub has not confirmed the deletion.")
        await model.confirmDelete()?.value
        #expect(await deletions.targets == [.day(day)])
    }

    /// Another day's refusal says nothing about this one, and points recorded since show as an ordinary day.
    @Test func onlyThisDayWithNothingLeftShowsAsRefused() async throws {
        let other = try #require(LocalDay("2026-11-12"))
        let deletions = ChartsDeletions(script: [])
        await deletions.setRefused([ticket(other)])
        let empty = DayModel(day: day, history: ChartsHistory(points: []), deletions: deletions)
        await empty.load()
        #expect(empty.deletion == .idle && !empty.dayIsGone && !empty.canDelete)

        await deletions.setRefused([ticket(day)])
        let since = DayModel(day: day, history: ChartsHistory(points: ChartsFixture.steady), deletions: deletions)
        await since.load()
        #expect(since.deletion == .idle && !since.dayIsGone && since.canDelete)
    }
}
