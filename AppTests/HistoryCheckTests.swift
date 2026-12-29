import Foundation
import Testing
import TrackexCore
import TrackexUI
@testable import Trackex

/// Holds its index read until the test answers it.
private actor ParkedHistory: HistoryReading {
    struct Unused: Error {}
    private var parked: [CheckedContinuation<HistoryValue<[DaySummary]>, any Error>] = []
    private(set) var reads = 0

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        reads += 1
        return try await withCheckedThrowingContinuation { parked.append($0) }
    }

    /// Gives up after a while, so a read that never starts fails the test rather than hanging it.
    func waitForRead(_ count: Int) async {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .seconds(5))
        while reads < count, clock.now < end { await Task.yield() }
    }

    /// Answers the oldest parked read.
    func answer(_ result: Result<HistoryValue<[DaySummary]>, any Error>) {
        guard !parked.isEmpty else { return }
        parked.removeFirst().resume(with: result)
    }

    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> { throw Unused() }
    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> { throw Unused() }
    func clipCircles() async throws -> [ZoneCircle] { [] }
    func invalidate(after target: DeletionTarget) async {}
}

/// A Settings read and the map taking or withdrawing the history status while it is out.
@Suite @MainActor struct HistoryCheckOwnershipTests {
    private let mapAnswer = HistoryFreshness(
        origin: .cache, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000), cause: .slow)
    private let success: Result<HistoryValue<[DaySummary]>, any Error> = .success(
        HistoryValue(value: [], origin: .hub, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000)))
    private let failure: Result<HistoryValue<[DaySummary]>, any Error> = .failure(HubError.unreachable)

    @Test(arguments: [false, true])
    func aReadParkedAcrossBothMapTransitionsPublishesNothing(fails: Bool) async {
        let check = HistoryCheck()
        let history = ParkedHistory()
        let stale = Task { await check.read(history) }
        await history.waitForRead(1)
        check.mapReports(mapAnswer)
        check.mapReports(nil)
        await history.answer(fails ? failure : success)
        await stale.value
        #expect(check.freshness == nil && check.failure == nil)
    }

    @Test func aStaleReadNeitherBlocksNorOverwritesTheNextOne() async {
        let check = HistoryCheck()
        let history = ParkedHistory()
        let stale = Task { await check.read(history) }
        await history.waitForRead(1)
        check.mapReports(mapAnswer)
        check.mapReports(nil)
        let fresh = Task { await check.read(history) }
        await history.waitForRead(2)
        await history.answer(success)
        await stale.value
        #expect(check.freshness == nil)
        await history.answer(failure)
        await fresh.value
        #expect(check.failure == .unreachable)
    }

    @Test func theFirstReadStillAnswersWhileTheMapHasNothing() async {
        let check = HistoryCheck()
        let history = ParkedHistory()
        let first = Task { await check.read(history) }
        await history.waitForRead(1)
        check.mapReports(nil)
        await history.answer(success)
        await first.value
        #expect(check.freshness?.origin == .hub)
    }
}
