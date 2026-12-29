import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// The map tests' own waits: a lost event fails a test, and a hold a test gave up on parks nothing.
@Suite struct MapTestWaitTests {
    private let day = MapFixture.day("2026-06-10")
    private let later = MapFixture.day("2026-06-11")

    private func stub() -> MapStubHistory {
        MapStubHistory(levels: [3: MapFixture.days(["2026-06-10", "2026-06-11"])])
    }

    @Test func anEventThatNeverComesIsReportedAndEndsTheTest() async throws {
        let passedTheWait = Mutex(false)
        try await withKnownIssue {
            try await requireEvent("the lost event", seconds: 0.02) { false }
            passedTheWait.withLock { $0 = true }
        } matching: { issue in
            issue.comments.contains { $0.rawValue.contains("never happened: the lost event") }
        }
        #expect(!passedTheWait.withLock { $0 }, "nothing after the wait runs, so no missing entry is read")
    }

    @Test func aTracksHoldReleasedBeforeTheReadDoesNotParkIt() async throws {
        let stub = stub()
        await stub.holdNextTracks()
        await stub.release()
        let rescue = rescue(isHeld: { await stub.isHolding }, release: { await stub.release() })
        #expect(try await stub.tracks(period: .all, level: 3).value.days.count == 2)
        rescue.cancel()
        #expect(await !rescue.value, "the read answered by itself")
    }

    @Test func aHeldTracksReadAnswersWithWhatWasStoredWhenItWasAsked() async throws {
        let stub = stub()
        await stub.holdNextTracks()
        let read = Task { try await stub.tracks(period: .all, level: 3) }
        #expect(await stub.waitUntilHolding())
        await stub.deleteDay(day)
        await stub.release()
        let value = try await read.value
        #expect(value.value.days.map(\.date) == [day, later])
        #expect(value.deletionSequence == 0)
        #expect(try await stub.tracks(period: .all, level: 3).value.days.map(\.date) == [later])
    }

    @Test func aDeletionsHoldReleasedBeforeTheReadDoesNotParkIt() async throws {
        let stub = stub()
        await stub.deleteDay(day)
        await stub.holdDeletionsRead()
        await stub.releaseDeletions()
        let rescue = rescue(isHeld: { await stub.isHoldingDeletions }, release: { await stub.releaseDeletions() })
        #expect(try await stub.dayDeletions() == [day: 1])
        rescue.cancel()
        #expect(await !rescue.value, "the read answered by itself")
    }

    @Test func aHeldDeletionsReadAnswersWithWhatWasStoredWhenItWasAsked() async throws {
        let stub = stub()
        await stub.deleteDay(day)
        await stub.holdDeletionsRead()
        let read = Task { try await stub.dayDeletions() }
        for _ in 0..<1_000 where await !stub.isHoldingDeletions { try await Task.sleep(for: .milliseconds(5)) }
        #expect(await stub.isHoldingDeletions)
        await stub.deleteDay(later)
        await stub.releaseDeletions()
        #expect(try await read.value == [day: 1])
        #expect(try await stub.dayDeletions() == [day: 1, later: 2])
    }

    /// Releases a read that parked although its hold was taken back, and answers whether it had to, so a broken stub
    /// fails the test instead of hanging it.
    private func rescue(
        isHeld: @escaping @Sendable () async -> Bool, release: @escaping @Sendable () async -> Void
    ) -> Task<Bool, Never> {
        Task {
            while !Task.isCancelled {
                if await isHeld() {
                    await release()
                    return true
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return false
        }
    }
}
