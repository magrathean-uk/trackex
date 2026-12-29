import Testing
import TrackexCore

@testable import Trackex

/// Retry Save and photo progress belong to the current invitation input (#121). Synthetic values only.
@Suite @MainActor struct InvitationRetryTests {
    /// A photo read that ends when the test says, whether or not it was cancelled.
    @MainActor private final class SlowPhoto {
        private var waiting: CheckedContinuation<InvitationCandidates.Choice, any Error>?

        func read() async throws -> InvitationCandidates.Choice {
            try await withCheckedThrowingContinuation { waiting = $0 }
        }

        func end(_ result: Result<InvitationCandidates.Choice, any Error>) async {
            while waiting == nil { await Task.yield() }
            waiting?.resume(with: result)
            waiting = nil
        }
    }

    @MainActor private final class Outcomes {
        var all: [Result<InvitationCandidates.Choice, any Error>] = []
    }

    private struct Unreadable: Error {}

    private static let endings: [Result<InvitationCandidates.Choice, any Error>] = [
        .success(.one("synthetic")), .failure(Unreadable()), .failure(CancellationError())
    ]

    private func start(_ photo: SlowPhoto, on input: PairingInput, into outcomes: Outcomes) -> Task<Void, Never> {
        input.readPhoto({ try await photo.read() }, finished: { outcomes.all.append($0) })
    }

    @Test func retryStaysForTheUnchangedInvitation() {
        let input = PairingInput()
        input.replace()
        #expect(!input.offersRetrySave)
        input.offerRetrySave(true, for: input.current)
        #expect(input.offersRetrySave)
        input.offerRetrySave(true, for: input.current)
        #expect(input.offersRetrySave)
        input.offerRetrySave(false, for: input.current)
        #expect(!input.offersRetrySave)
    }

    /// Back, edit, paste and scan all call `replace`.
    @Test func newerInputHidesTheRetryOfTheEarlierInvitation() {
        let input = PairingInput()
        input.offerRetrySave(true, for: input.current)
        input.replace()
        #expect(!input.offersRetrySave)
    }

    @Test func aPickedPhotoHidesTheRetryOfTheEarlierInvitation() async {
        let input = PairingInput()
        let photo = SlowPhoto()
        input.offerRetrySave(true, for: input.current)
        let read = start(photo, on: input, into: Outcomes())
        #expect(!input.offersRetrySave)
        await photo.end(.failure(Unreadable()))
        await read.value
        #expect(!input.offersRetrySave)
    }

    @Test func aLateNotSavedOutcomeOffersNothingForNewerInput() {
        let input = PairingInput()
        let first = input.current
        input.replace()
        input.offerRetrySave(true, for: first)
        #expect(!input.offersRetrySave)
    }

    @Test(arguments: 0..<3) func replacedPhotoClearsProgressAtOnceAndSaysNothingLater(ending: Int) async {
        let input = PairingInput()
        let photo = SlowPhoto()
        let outcomes = Outcomes()
        let read = start(photo, on: input, into: outcomes)
        #expect(input.isReadingPhoto)
        input.replace()
        #expect(!input.isReadingPhoto)
        #expect(read.isCancelled)
        await photo.end(Self.endings[ending])
        await read.value
        #expect(!input.isReadingPhoto)
        #expect(outcomes.all.isEmpty)
    }

    @Test(arguments: 0..<3) func anOlderPhotoLeavesTheNewerOneReading(ending: Int) async {
        let input = PairingInput()
        let (older, newer) = (SlowPhoto(), SlowPhoto())
        let (olderOutcomes, newerOutcomes) = (Outcomes(), Outcomes())
        let first = start(older, on: input, into: olderOutcomes)
        let second = start(newer, on: input, into: newerOutcomes)
        await older.end(Self.endings[ending])
        await first.value
        #expect(input.isReadingPhoto)
        #expect(olderOutcomes.all.isEmpty)
        await newer.end(.success(.one("newer")))
        await second.value
        #expect(!input.isReadingPhoto)
        #expect(newerOutcomes.all.count == 1)
    }

    @Test(arguments: 0..<3) func aCurrentPhotoClearsProgressHoweverItEnds(ending: Int) async {
        let input = PairingInput()
        let photo = SlowPhoto()
        let outcomes = Outcomes()
        let read = start(photo, on: input, into: outcomes)
        await photo.end(Self.endings[ending])
        await read.value
        #expect(!input.isReadingPhoto)
        // A cancellation has nothing to tell the person.
        #expect(outcomes.all.count == (ending == 2 ? 0 : 1))
    }

    @Test func leavingThePageCancelsThePhotoAndKeepsTheRetry() async {
        let input = PairingInput()
        let photo = SlowPhoto()
        let outcomes = Outcomes()
        let read = start(photo, on: input, into: outcomes)
        input.offerRetrySave(true, for: input.current)
        input.cancelPhoto()
        #expect(!input.isReadingPhoto)
        #expect(input.offersRetrySave)
        await photo.end(.failure(Unreadable()))
        await read.value
        #expect(outcomes.all.isEmpty)
    }
}
