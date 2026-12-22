import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// History whose first rules read parks until released, while a newer revision is announced.
private actor ParkedRulesHistory: HistoryReading {
    nonisolated let changes: AsyncStream<Int64>
    nonisolated let announce: AsyncStream<Int64>.Continuation
    private var current = ClipRules(circles: [], purgedAreas: [], revision: 1)
    private var gate: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?
    private var reads = 0
    nonisolated let advances = Mutex<Int64?>(nil)
    nonisolated func rulesRevisionNow() -> Int64? { advances.withLock { $0 } }

    init() { (changes, announce) = AsyncStream<Int64>.makeStream() }

    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> {
        HistoryValue(value: DayDetail(date: date, points: ChartsFixture.steady), origin: .hub, fetchedAt: Date())
    }

    func clipRules() async throws -> ClipRules {
        reads += 1
        let seen = current
        if reads == 1 {
            await withCheckedContinuation { continuation in
                gate = continuation
                entered?.resume()
                entered = nil
            }
        }
        // Simulate a write immediately after each captured read, before publication.
        if advances.withLock({ $0 != nil }) {
            let next = Int64(reads + 1)
            current = ClipRules(circles: [], purgedAreas: [], revision: next)
            advances.withLock { $0 = next }
        }
        return seen
    }

    func waitUntilParked() async {
        if gate != nil { return }
        await withCheckedContinuation { entered = $0 }
    }

    func apply(_ rules: ClipRules) { current = rules }
    func release() { gate?.resume(); gate = nil }

    nonisolated func clipRuleChanges() -> AsyncStream<Int64> { changes }
    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> { throw ChartsStubError() }
    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> { throw ChartsStubError() }
    func clipCircles() async throws -> [ZoneCircle] { current.circles }
    func invalidate(after target: DeletionTarget) async {}
}

/// A zone applied while Day is still loading is not lost (round 3 medium 4).
@MainActor @Suite struct DayRulesDuringLoadTests {
    @Test func aRevisionAnnouncedDuringLoadIsShownOnceLoaded() async throws {
        let history = ParkedRulesHistory()
        let model = DayModel(day: LocalDay("2026-11-13")!, history: history, deletions: ChartsDeletions(script: []))
        let follower = Task { await model.followRules() }
        defer { follower.cancel() }
        let load = Task { await model.load() }

        await history.waitUntilParked()
        let zone = ZoneCircle(centre: Coordinate(latitude: 51, longitude: 0), radiusMetres: 80)
        await history.apply(ClipRules(circles: [zone], purgedAreas: [], revision: 2))
        history.announce.yield(2)
        // The follower runs on the main actor, which this test holds only between awaits; give it time to take
        // the announcement while the load is parked.
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.latestRulesRevision == 2)
        await history.release()
        await load.value

        let deadline = Date().addingTimeInterval(2)
        while model.clipCircles != [zone], Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.clipCircles == [zone])
        #expect(model.rulesRevision == 2)
    }

    @Test func liveAnnouncementAheadOfReadFailsClosedAndCanRetry() async throws {
        let history = ParkedRulesHistory()
        let model = DayModel(day: LocalDay("2026-11-13")!, history: history, deletions: ChartsDeletions(script: []))
        let follower = Task { await model.followRules() }
        defer { follower.cancel() }
        let load = Task { await model.load() }
        await history.waitUntilParked()
        await history.release()
        await load.value
        await history.apply(ClipRules(circles: [], purgedAreas: [], revision: 6))
        history.announce.yield(7)
        let deadline = Date().addingTimeInterval(2)
        while model.latestRulesRevision != 7, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        while model.phase == .loading, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        if case .failed = model.phase {} else { Issue.record("Superseded rules must not be shown") }
        #expect(!model.canExport)
        await history.apply(ClipRules(circles: [], purgedAreas: [], revision: 7))
        await model.load()
        #expect(model.phase == .ready)
        #expect(model.rulesRevision == 7)
        #expect(model.canExport)
    }

    @Test func editsAfterEverySnapshotWithdrawTheDayUntilRetry() async {
        let history = ParkedRulesHistory()
        history.advances.withLock { $0 = 1 }
        let model = DayModel(day: LocalDay("2026-11-13")!, history: history, deletions: ChartsDeletions(script: []))
        let load = Task { await model.load() }
        await history.waitUntilParked()
        await history.release()
        await load.value
        if case .failed = model.phase {} else { Issue.record("Expected retry after four superseded reads") }
        #expect(model.latestRulesRevision == 5)
        #expect(!model.canExport && model.lines.isEmpty && model.tripMarks.isEmpty)
        history.advances.withLock { $0 = nil }
        await model.load()
        #expect(model.phase == .ready && model.rulesRevision == 5)
        #expect(model.canExport && !model.lines.isEmpty)
    }
}
