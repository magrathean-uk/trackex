import Foundation
import Testing
import TrackexCore
@testable import Trackex

/// The question about points already inside a zone is asked until it is answered, and one per zone.
@Suite @MainActor struct ZoneOfferTests {
    private let here = Coordinate(latitude: 10, longitude: 20)
    private let there = Coordinate(latitude: 11, longitude: 21)

    /// The app ends with the question open: a new process has a new keeper over the same defaults.
    @Test func anUnansweredOfferIsAskedAgainAfterARelaunch() async throws {
        let defaults = freshDefaults(), store = FakeZones()
        let first = ZoneEditorModel(store: store, deletions: NoDeletions(), keeper: PurgeOfferKeeper(defaults: defaults))
        first.beginNew(at: here)
        await first.saveDraft()
        let asked = try #require(first.offer)

        let second = ZoneEditorModel(store: store, deletions: NoDeletions(), keeper: PurgeOfferKeeper(defaults: defaults))
        await second.askUnanswered()
        #expect(second.offer == asked)
        second.declinePurge(asked)

        let third = ZoneEditorModel(store: store, deletions: NoDeletions(), keeper: PurgeOfferKeeper(defaults: defaults))
        await third.askUnanswered()
        #expect(third.offer == nil, "answered once, never asked again")
    }

    @Test func aZoneThatWasNotSavedLeavesNoQuestionBehind() async {
        let defaults = freshDefaults(), store = FakeZones()
        store.failSaves = true
        let keeper = PurgeOfferKeeper(defaults: defaults)
        let model = ZoneEditorModel(store: store, deletions: NoDeletions(), keeper: keeper)
        model.beginNew(at: here)
        await model.saveDraft()
        #expect(keeper.unanswered.isEmpty && model.offer == nil)
        // The same for a zone deleted before it was answered.
        keeper.markUnanswered(UUID())
        await model.askUnanswered()
        #expect(keeper.unanswered.isEmpty && model.offer == nil)
    }

    /// A deletion still being issued when another zone is saved, and refused afterwards, is not lost from the screen.
    @Test func aFailedDeletionIsStillReportedAfterAnotherZoneWasSaved() async throws {
        let deletions = HeldDeletions()
        let model = ZoneEditorModel(store: FakeZones(), deletions: deletions)
        model.beginNew(at: here)
        await model.saveDraft()
        let first = try #require(model.offer)
        model.acceptPurge(first)
        for await _ in deletions.entered { break }

        model.beginNew(at: there)
        await model.saveDraft()
        let other = try #require(model.offer)
        #expect(other.id != first.id && other.outcome == .offered)
        deletions.fail()
        model.declinePurge(other)

        let deadline = Date().addingTimeInterval(10)
        while model.offer?.outcome != .failed, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(model.offer?.id == first.id && model.offer?.outcome == .failed)
    }
}

/// An area deletion that waits until the test makes it fail.
private final class HeldDeletions: DeletionCoordinator, @unchecked Sendable {
    let entered: AsyncStream<Void>
    private let entry: AsyncStream<Void>.Continuation
    private let gate: AsyncStream<Void>
    private let opened: AsyncStream<Void>.Continuation

    init() {
        (entered, entry) = AsyncStream<Void>.makeStream()
        (gate, opened) = AsyncStream<Void>.makeStream()
    }

    func fail() { opened.finish() }

    func delete(_ target: DeletionTarget) async throws -> DeletionTicket {
        entry.yield()
        for await _ in gate {}
        throw HubError.unreachable
    }
    func state(of id: DeletionID) async throws -> DeletionState { throw HubError.notPaired }
    func updates(for id: DeletionID) -> AsyncStream<DeletionState> { AsyncStream { $0.finish() } }
    func pending() async throws -> [DeletionTicket] { [] }
}
