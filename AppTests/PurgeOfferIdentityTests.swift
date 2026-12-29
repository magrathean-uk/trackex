import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexWatchSync
@testable import Trackex

/// A purge offer is answered only as it was shown, its deletion is followed whoever is on screen, and nothing of it
/// outlives a reset.
@Suite @MainActor struct PurgeOfferIdentityTests {
    private let here = Coordinate(latitude: 10, longitude: 20)

    /// A saved new zone and the question asked about it.
    private func asked(_ model: ZoneEditorModel) async throws -> PurgeOffer {
        model.beginNew(at: here)
        await model.saveDraft()
        return try #require(model.openQuestion)
    }

    // MARK: The answer

    /// The zone was enlarged while the question stood: the old buttons delete nothing, over either circle.
    @Test func anAnswerToAReplacedOfferDoesNothingUntilTheNewOneIsConfirmed() async throws {
        let deletions = TicketedDeletions(), keeper = PurgeOfferKeeper()
        let model = ZoneEditorModel(store: FakeZones(), deletions: deletions, keeper: keeper)
        let shown = try await asked(model)
        var larger = shown
        larger.circle.radiusMetres = 500
        keeper.ask(larger)

        model.acceptPurge(shown)
        model.declinePurge(shown)
        for _ in 0..<50 { await Task.yield() }
        #expect(deletions.deleted.isEmpty)
        #expect(model.openQuestion == larger, "the new question still stands")

        deletions.release()
        model.acceptPurge(larger)
        model.acceptPurge(larger)
        try await until { model.offer?.outcome == .pending(phone: 3) }
        #expect(deletions.deleted == [.area(larger.circle)], "once, over the circle the owner saw")
    }

    /// Another zone's question took the first place meanwhile: the answer still goes to the one that was shown.
    @Test func anAnswerGoesToTheOfferItWasGivenFor() async throws {
        let deletions = TicketedDeletions(), keeper = PurgeOfferKeeper()
        let model = ZoneEditorModel(store: FakeZones(), deletions: deletions, keeper: keeper)
        let shown = try await asked(model)
        let other = PurgeOffer(
            id: UUID(), zoneName: "Zone 2",
            circle: ZoneCircle(centre: Coordinate(latitude: 11, longitude: 21), radiusMetres: 200), outcome: .offered)
        keeper.ask(other)
        #expect(model.openQuestion == other)

        deletions.release()
        model.acceptPurge(shown)
        try await until { keeper[shown.id]?.outcome == .pending(phone: 3) }
        #expect(deletions.deleted == [.area(shown.circle)])
        #expect(model.openQuestion == other)
    }

    /// The alert's buttons keep the offer they were drawn with: another one waits until the alert has closed.
    @Test func theAlertNeverExchangesTheQuestionUnderItsButtons() {
        func offer(_ radius: Double) -> PurgeOffer {
            PurgeOffer(id: UUID(), zoneName: "Zone", circle: ZoneCircle(centre: here, radiusMetres: radius), outcome: .offered)
        }
        let small = offer(150), large = offer(500)
        var question = PurgeQuestion()
        let asksAtOnce = question.follow(small)
        #expect(!asksAtOnce && question.shown == small)
        let asksLater = question.follow(large)
        #expect(asksLater && question.shown == nil, "closed first")
        question.ask(large)
        #expect(question.shown == large)
        question.ask(small)
        #expect(question.shown == large)
        let answered = question.follow(nil)
        #expect(!answered && question.shown == nil)
        question.ask(nil)
        #expect(question.shown == nil)
    }

    /// Done was drawn under "pending" and tapped after the hub had answered.
    @Test func doneAlsoPutsAwayAResultConfirmedMeanwhileButNeverAnUnreadRefusal() {
        let keeper = PurgeOfferKeeper()
        let model = ZoneEditorModel(store: FakeZones(), deletions: NoDeletions(), keeper: keeper)
        func drawn(then outcome: PurgeOffer.Outcome, ticket: Int64 = 1) -> PurgeOffer {
            var offer = PurgeOffer(
                id: UUID(), zoneName: "Zone", circle: ZoneCircle(centre: here, radiusMetres: 150), outcome: .pending(phone: 3))
            offer.ticket = DeletionID(rawValue: 1)
            keeper[offer.id] = offer
            keeper[offer.id]?.outcome = outcome
            keeper[offer.id]?.ticket = ticket == 0 ? nil : DeletionID(rawValue: ticket)
            return offer
        }
        let confirmed = drawn(then: .confirmed(phone: 3, hub: 9))
        model.dismissResult(confirmed)
        #expect(keeper[confirmed.id] == nil)
        let refused = drawn(then: .quarantined(phone: 3, code: "bad_area"))
        model.dismissResult(refused)
        #expect(keeper[refused.id] != nil)
        let askedAgain = drawn(then: .offered, ticket: 0)
        model.dismissResult(askedAgain)
        #expect(keeper[askedAgain.id]?.outcome == .offered)
        // The zone was enlarged and that deletion confirmed too: an old line's Done has not read this result.
        let later = drawn(then: .confirmed(phone: 4, hub: 12), ticket: 2)
        model.dismissResult(later)
        #expect(keeper[later.id]?.outcome == .confirmed(phone: 4, hub: 12))
    }

    // MARK: Following the deletion

    /// The editor that asked is gone before the store answers, and a new one has already started.
    @Test func aDeletionIsFollowedWhenItsEditorWasReplacedBeforeTheTicketCame() async throws {
        let deletions = TicketedDeletions(), keeper = PurgeOfferKeeper()
        var first: ZoneEditorModel? = ZoneEditorModel(store: FakeZones(), deletions: deletions, keeper: keeper)
        let shown = try await asked(try #require(first))
        first?.acceptPurge(shown)
        try await until { deletions.deleted.count == 1 }
        weak let gone = first
        first = nil
        #expect(gone == nil, "nothing keeps the first editor")

        let second = ZoneEditorModel(store: FakeZones(), deletions: deletions, keeper: keeper)
        second.start()
        defer { second.stop() }
        #expect(second.offer?.outcome == .removing && !keeper.isWatched(shown.id))
        deletions.release()
        try await until { second.offer?.outcome == .pending(phone: 3) }
        try await until { deletions.followers == 1 }
        // Coming back once more finds it followed.
        second.start()
        for _ in 0..<50 { await Task.yield() }

        deletions.settle(.quarantined(localDeleted: 3, errorCode: "bad_area"))
        try await until { second.offer?.outcome == .quarantined(phone: 3, code: "bad_area") }
        #expect(deletions.followers == 1, "one watcher")
        #expect(deletions.deleted.count == 1, "deleted once")
    }

    // MARK: Reset

    @Test func aRetiredKeeperForgetsEveryOfferAndTakesNone() async throws {
        let defaults = freshDefaults()
        for outcome in [PurgeOffer.Outcome.offered, .pending(phone: 3), .failed, .confirmed(phone: 3, hub: 9)] {
            let deletions = TicketedDeletions(), keeper = PurgeOfferKeeper(defaults: defaults)
            deletions.release()
            let model = ZoneEditorModel(store: FakeZones(), deletions: deletions, keeper: keeper)
            let shown = try await asked(model)
            if case .pending = outcome {
                model.acceptPurge(shown)
                try await until { keeper.isWatched(shown.id) }
            } else {
                keeper[shown.id]?.outcome = outcome
            }
            let before = deletions.deleted.count

            keeper.retire()
            #expect(model.offer == nil && keeper.offers.isEmpty && !keeper.isWatched(shown.id))
            // What was still under way in the old editor.
            model.acceptPurge(shown)
            deletions.settle(.confirmed(localDeleted: 3, hubDeleted: 9))
            keeper.ask(shown)
            for _ in 0..<50 { await Task.yield() }
            #expect(model.offer == nil, "\(outcome)")
            #expect(deletions.deleted.count == before)
        }
    }

    /// The store answers after the reset began: the late ticket shows nothing and is not followed.
    @Test func aTicketThatComesAfterTheResetIsDropped() async throws {
        let deletions = TicketedDeletions(), keeper = PurgeOfferKeeper()
        let model = ZoneEditorModel(store: FakeZones(), deletions: deletions, keeper: keeper)
        model.acceptPurge(try await asked(model))
        try await until { deletions.deleted.count == 1 }
        keeper.retire()
        deletions.release()
        for _ in 0..<50 { await Task.yield() }
        #expect(model.offer == nil && deletions.followers == 0)
    }

    @Test func aResetGivesTheNextInstallationANewKeeper() {
        let old = PurgeOfferKeeper.shared
        old[UUID()] = PurgeOffer(
            id: UUID(), zoneName: "Zone 1", circle: ZoneCircle(centre: here, radiusMetres: 150), outcome: .failed)
        PurgeOfferKeeper.replaceShared()
        #expect(PurgeOfferKeeper.shared !== old)
        #expect(old.offers.isEmpty && PurgeOfferKeeper.shared.offers.isEmpty)
    }

    /// The reset's own step, not only the keeper's method. It runs without a model, as a reset resumed at launch does.
    @Test func theResetsFirstStepRetiresTheSharedKeeper() async throws {
        let directory = try LaunchMigrationTests.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = PurgeOfferKeeper.shared
        let zone = UUID()
        old[zone] = PurgeOffer(
            id: zone, zoneName: "Zone 1", circle: ZoneCircle(centre: here, radiusMetres: 150), outcome: .offered)
        let reset = ResetTrackex.live(
            model: nil, marker: ResetMarker(url: directory.appendingPathComponent("reset.json")), request: WatchErase(),
            log: ResetLog(url: nil))
        _ = try await reset.runStep(.stopTracking)
        #expect(PurgeOfferKeeper.shared !== old && PurgeOfferKeeper.shared.offer == nil)
        #expect(old.offers.isEmpty)
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition(), "timed out")
    }
}

/// An area deletion whose ticket waits for `release`, and whose updates the test sends to every follower.
private final class TicketedDeletions: DeletionCoordinator, Sendable {
    private struct State {
        var deleted: [DeletionTarget] = []
        var updates: [AsyncStream<DeletionState>.Continuation] = []
        var released = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }
    private let state = Mutex(State())

    var deleted: [DeletionTarget] { state.withLock { $0.deleted } }
    var followers: Int { state.withLock { $0.updates.count } }

    func release() {
        let waiting = state.withLock { state in
            state.released = true
            defer { state.waiting = [] }
            return state.waiting
        }
        for continuation in waiting { continuation.resume() }
    }

    func settle(_ outcome: DeletionState) {
        for continuation in state.withLock({ $0.updates }) {
            continuation.yield(outcome)
            continuation.finish()
        }
    }

    func delete(_ target: DeletionTarget) async throws -> DeletionTicket {
        await withCheckedContinuation { continuation in
            let now = state.withLock { state in
                state.deleted.append(target)
                if !state.released { state.waiting.append(continuation) }
                return state.released
            }
            if now { continuation.resume() }
        }
        return DeletionTicket(id: DeletionID(rawValue: 1), target: target, localDeleted: 3)
    }
    func state(of id: DeletionID) async throws -> DeletionState { .pending(localDeleted: 3) }
    func updates(for id: DeletionID) -> AsyncStream<DeletionState> {
        let (stream, continuation) = AsyncStream<DeletionState>.makeStream()
        state.withLock { $0.updates.append(continuation) }
        return stream
    }
    func pending() async throws -> [DeletionTicket] { [] }
}
