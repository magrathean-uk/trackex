import Foundation
import Testing
import TrackexCore
@testable import Trackex

/// U-F2: a purge watcher left over from one zone must not write onto the next zone's purge offer.
@Suite @MainActor struct ZonePurgeWatcherTests {
    @Test func aStalePurgeWatcherDoesNotOverwriteTheNextZonesOffer() async throws {
        let deletions = ScriptedDeletions()
        let keeper = PurgeOfferKeeper()
        let model = ZoneEditorModel(store: AcceptingZones(), deletions: deletions, keeper: keeper)

        model.beginNew(at: Coordinate(latitude: 10, longitude: 20))
        await model.saveDraft()
        let first = try #require(model.offer)
        model.acceptPurge(first)
        try await until { keeper[first.id]?.outcome == .pending(phone: 3) }
        #expect(model.offer?.id == first.id)
        try #require(keeper.isWatched(first.id), "the first zone's purge is followed")

        // A second zone is saved while the first zone's purge is still unconfirmed on the hub.
        model.beginNew(at: Coordinate(latitude: 11, longitude: 21))
        await model.saveDraft()
        let second = try #require(model.offer)
        #expect(second.id != first.id && second.outcome == .offered)

        deletions.continuation.yield(.confirmed(localDeleted: 3, hubDeleted: 9))
        deletions.continuation.finish()
        // The watcher leaves the keeper only after it has read every update, so both offers are final here.
        try await until { !keeper.isWatched(first.id) }

        #expect(keeper[first.id]?.outcome == .confirmed(phone: 3, hub: 9))
        #expect(keeper[second.id]?.outcome == .offered)
        #expect(keeper[second.id]?.ticket == nil)
        #expect(model.offer?.id == second.id)
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), "timed out")
    }
}

/// An area deletion that answers at once, with an update stream the test drives. The stream's first state is
/// the pending one the editor shows after Remove.
private final class ScriptedDeletions: DeletionCoordinator, @unchecked Sendable {
    private let stream: AsyncStream<DeletionState>
    let continuation: AsyncStream<DeletionState>.Continuation

    init() {
        (stream, continuation) = AsyncStream<DeletionState>.makeStream()
        continuation.yield(.pending(localDeleted: 3))
    }

    func delete(_ target: DeletionTarget) async throws -> DeletionTicket {
        DeletionTicket(id: DeletionID(rawValue: 1), target: target, localDeleted: 3)
    }
    func state(of id: DeletionID) async throws -> DeletionState { .pending(localDeleted: 3) }
    func updates(for id: DeletionID) -> AsyncStream<DeletionState> { stream }
    func pending() async throws -> [DeletionTicket] { [] }
}

private final class AcceptingZones: ZoneStoring, @unchecked Sendable {
    func zones() async throws -> [Zone] { [] }
    func save(_ zone: Zone) async throws {}
    func remove(id: UUID) async throws {}
    func updates() -> AsyncStream<[Zone]> { AsyncStream { $0.finish() } }
}
