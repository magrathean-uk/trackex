import Foundation
import Testing
import TrackexCore
import TrackexImport
@testable import Trackex

/// Page 8, Loading (docs/design/DESIGN.md, "First run"): stage order, a fraction only for a known total, failure
/// and Try again, Health left out unless opted in, and leaving mid-run. Time is a hand-moved clock.
@MainActor
private final class FakeLoadingSource: OnboardingLoadingSource {
    var historyResults: [Result<Int, any Error>] = [.success(12)]
    var healthRunning = false
    var healthProgress: HealthImportProgress?
    var healthFailure: String?
    var status: OutboxStatus?
    /// What the queue holds once a drain has run.
    var statusAfterDrain: OutboxStatus? = OutboxStatus()
    var tilesAvailable = false
    /// Runs inside the drain, before the queue takes its final state.
    var duringDrain: (@MainActor () async -> Void)?
    private(set) var events: [String] = []

    var healthImportRunning: Bool { healthRunning }
    var healthImportProgress: HealthImportProgress? { healthProgress }
    var healthImportFailure: String? { healthFailure }
    var outboxStatus: OutboxStatus? { status }
    var tileRefreshAvailable: Bool { tilesAvailable }

    func readHistory() async throws -> Int {
        events.append("history")
        let result = historyResults.count > 1 ? historyResults.removeFirst() : historyResults[0]
        return try result.get()
    }

    func drainOutbox() async {
        events.append("outbox")
        await duringDrain?()
        status = statusAfterDrain
    }

    func refreshTiles() async throws { events.append("tiles") }

    func retryHealthImport() async {
        events.append("retryHealth")
        healthFailure = nil
        healthRunning = true
    }
}

/// A source that keeps the protocol defaults, to prove the tile stage is absent without v1.1.
@MainActor
private final class DefaultSeamSource: OnboardingLoadingSource {
    var healthImportRunning: Bool { false }
    var healthImportProgress: HealthImportProgress? { nil }
    var outboxStatus: OutboxStatus? { OutboxStatus() }
    func readHistory() async throws -> Int { 3 }
    func drainOutbox() async {}
}

@MainActor
private final class ManualClock {
    var now: Duration = .zero
    /// Runs after each sleep, so a test can change the source as time passes.
    var onSleep: (Duration) -> Void = { _ in }
    /// Sleeps taken so far; the test stops a run that never settles by throwing from the limit.
    var sleeps = 0
    var limit = 10_000

    func sleep(_ duration: Duration) async throws {
        sleeps += 1
        if sleeps > limit { throw CancellationError() }
        now += duration
        onSleep(now)
        await Task.yield()
    }
}

@MainActor
private func runner(_ source: any OnboardingLoadingSource, _ clock: ManualClock) -> OnboardingReadinessRunner {
    OnboardingReadinessRunner(
        source: source, uptime: { clock.now }, sleep: { try await clock.sleep($0) },
        longWait: .seconds(45), tick: .seconds(1))
}

@Suite @MainActor struct OnboardingReadinessModelTests {
    @Test func stagesAreInOrderAndHealthAndTilesAreOptional() {
        let all = OnboardingReadiness(includesHealth: true, includesTiles: true)
        #expect(all.stages.map(\.id) == [.history, .health, .outbox, .tiles])
        let plain = OnboardingReadiness(includesHealth: false, includesTiles: false)
        #expect(plain.stages.map(\.id) == [.history, .outbox])
        #expect(plain.stage(.health) == nil && !plain.includesHealth && !plain.healthPending)
        #expect(plain.stages.map(\.title) == ["Read history", "Send waiting points"])
    }

    @Test func aFractionExistsOnlyForAKnownTotal() {
        var readiness = OnboardingReadiness(includesHealth: true, includesTiles: false)
        readiness.begin(.health)
        #expect(readiness.stage(.health)?.fraction == nil)
        #expect(readiness.stage(.health)?.detail == "Getting started")
        readiness.setProgress(.health, count: .init(done: 3, total: 0))
        #expect(readiness.stage(.health)?.fraction == nil)
        readiness.setProgress(.health, count: .init(done: 12, total: 40))
        #expect(readiness.stage(.health)?.fraction == 0.3)
        #expect(readiness.stage(.health)?.detail == "12 of 40 workouts")
        readiness.begin(.history)
        #expect(readiness.stage(.history)?.fraction == nil)
        readiness.finish(.health)
        #expect(readiness.stage(.health)?.fraction == nil)
    }

    @Test func aFailureWaitsForTheActiveStageThenShowsItsCauseAndRetryResetsIt() {
        var readiness = OnboardingReadiness(includesHealth: false, includesTiles: false)
        readiness.begin(.history)
        readiness.fail(.history, cause: "No response from hub")
        #expect(readiness.phase(elapsed: .seconds(2), longWait: .seconds(45)) == .failed(.history, "No response from hub"))
        #expect(readiness.stage(.history)?.detail == "No response from hub")
        #expect(readiness.stage(.outbox)?.detail == "Queued")
        #expect(readiness.resetFailed() == [.history])
        #expect(readiness.stage(.history)?.state == .waiting)
        #expect(readiness.failure == nil)
    }

    @Test func healthDoesNotHoldTheMapBackPastTheLongWait() {
        var readiness = OnboardingReadiness(includesHealth: true, includesTiles: false)
        readiness.begin(.health)
        readiness.finish(.history)
        readiness.finish(.outbox)
        #expect(readiness.phase(elapsed: .seconds(10), longWait: .seconds(45)) == .working)
        #expect(readiness.phase(elapsed: .seconds(45), longWait: .seconds(45)) == .ready)
        #expect(readiness.healthPending)
        var slow = OnboardingReadiness(includesHealth: false, includesTiles: false)
        slow.begin(.history)
        #expect(slow.phase(elapsed: .seconds(60), longWait: .seconds(45)) == .longWait)
    }

    @Test func elapsedTimeIsShownAsMinutesAndSeconds() {
        #expect(OnboardingReadiness.elapsedText(.seconds(24)) == "00:24")
        #expect(OnboardingReadiness.elapsedText(.seconds(125)) == "02:05")
        #expect(OnboardingReadiness.elapsedText(.seconds(3723)) == "1:02:03")
        #expect(OnboardingReadiness.historyNote(days: 1) == "1 day")
    }
}

@Suite @MainActor struct OnboardingReadinessRunnerTests {
    @Test func withoutHealthTheStagesRunInOrderAndTheTileStageIsAbsentOnTheDefaultSeam() async {
        let clock = ManualClock()
        let run = runner(DefaultSeamSource(), clock)
        #expect(run.readiness.stages.map(\.id) == [.history, .outbox])
        await run.run()
        #expect(run.phase == .ready)
        #expect(run.readiness.stages.allSatisfy { $0.state == .done })
        #expect(run.readiness.stage(.history)?.note == "3 days")
    }

    @Test func tilesRunLastWhenTheSourceHasThem() async {
        let source = FakeLoadingSource()
        source.tilesAvailable = true
        let run = runner(source, ManualClock())
        await run.run()
        #expect(source.events == ["history", "outbox", "tiles"])
        #expect(run.phase == .ready)
    }

    @Test func healthShowsOnlyWhenOptedInAndItsProgressIsReal() async {
        let source = FakeLoadingSource()
        source.healthRunning = true
        let clock = ManualClock()
        clock.onSleep = { now in
            if now == .seconds(1) { source.healthProgress = HealthImportProgress(done: 12, total: 40, pointsRead: 900) }
            if now == .seconds(3) { source.healthRunning = false }
        }
        let run = runner(source, clock)
        #expect(run.readiness.stages.map(\.id) == [.history, .health, .outbox])
        await run.run()
        #expect(run.phase == .ready)
        #expect(run.readiness.stage(.health)?.state == .done)
        #expect(run.elapsed >= .seconds(3))
    }

    @Test func aLongHealthImportIsNotWaitedFor() async {
        let source = FakeLoadingSource()
        source.healthRunning = true
        let clock = ManualClock()
        let run = runner(source, clock)
        await run.run()
        #expect(run.phase == .ready)
        #expect(run.readiness.healthPending && run.readiness.stage(.health)?.state == .active)
        #expect(run.elapsed >= .seconds(45) && run.elapsed < .seconds(50))
        #expect(run.readiness.stage(.history)?.state == .done)
    }

    @Test func aFailedReadShowsItsCauseAndTryAgainRunsOnlyWhatIsLeft() async {
        let source = FakeLoadingSource()
        source.historyResults = [.failure(HubError.unreachable), .success(5)]
        let run = runner(source, ManualClock())
        await run.run()
        #expect(run.phase == .failed(.history, "No response from hub"))
        #expect(source.events == ["history"])
        await run.run()
        #expect(run.phase == .ready)
        #expect(source.events == ["history", "history", "outbox"])
        #expect(run.readiness.stage(.history)?.note == "5 days")
    }

    @Test func waitingPointsTheHubDoesNotTakeFailTheOutboxStage() async {
        let source = FakeLoadingSource()
        source.status = OutboxStatus(pendingPoints: 40, queuedOperations: 2)
        source.statusAfterDrain = OutboxStatus(pendingPoints: 10, queuedOperations: 1)
        let run = runner(source, ManualClock())
        await run.run()
        guard case .failed(.outbox, _) = run.phase else {
            Issue.record("expected an outbox failure, got \(run.phase)")
            return
        }
        source.statusAfterDrain = OutboxStatus()
        await run.run()
        #expect(run.phase == .ready)
        #expect(run.readiness.stage(.outbox)?.note == "10 points sent")
    }

    @Test func anUnreadableQueueFailsTheOutboxStageAsUnknownNotAsNothingWaiting() async {
        let source = FakeLoadingSource()
        source.statusAfterDrain = nil
        let run = runner(source, ManualClock())
        await run.run()
        #expect(run.phase == .failed(.outbox, "This iPhone could not read its upload queue"))
        source.statusAfterDrain = OutboxStatus()
        await run.run()
        #expect(run.phase == .ready)
        #expect(run.readiness.stage(.outbox)?.note == "Queue is empty")
    }

    @Test func refusedPointsFailTheOutboxStageWithTheirOwnCause() async {
        let source = FakeLoadingSource()
        source.status = OutboxStatus(pendingPoints: 3, queuedOperations: 1)
        source.statusAfterDrain = OutboxStatus(pendingPoints: 3, quarantinedOperations: 1, quarantinedPoints: 3)
        let run = runner(source, ManualClock())
        await run.run()
        #expect(run.phase == .failed(.outbox, "The hub refused 3 points"))
    }

    @Test func aGenuinelyEmptyQueueSaysNothingWasWaiting() async {
        let source = FakeLoadingSource()
        source.status = OutboxStatus()
        let run = runner(source, ManualClock())
        await run.run()
        #expect(run.phase == .ready)
        #expect(run.readiness.stage(.outbox)?.note == "Nothing was waiting")
    }

    @Test func aDeletionOnlyQueueNeverSaysNothingWasWaiting() async {
        let source = FakeLoadingSource()
        source.status = OutboxStatus(queuedOperations: 1, pendingDeletions: 1)
        let run = runner(source, ManualClock())
        await run.run()
        #expect(run.phase == .ready)
        #expect(run.readiness.stage(.outbox)?.note == "Queue is empty")
    }

    @Test func aDeletionTheHubDoesNotTakeFailsTheOutboxStage() async {
        let source = FakeLoadingSource()
        source.status = OutboxStatus(queuedOperations: 1, pendingDeletions: 1)
        source.statusAfterDrain = source.status
        let run = runner(source, ManualClock())
        await run.run()
        #expect(run.phase == .failed(.outbox, "The hub did not take them yet"))
    }

    @Test func heldPointsAreNeverCountedAsSent() async {
        let source = FakeLoadingSource()
        source.status = OutboxStatus(
            pendingPoints: 50, queuedOperations: 1, quarantinedOperations: 1, quarantinedPoints: 40)
        let run = runner(source, ManualClock())
        await run.run()
        #expect(run.phase == .ready)
        #expect(run.readiness.stage(.outbox)?.note == "10 points sent")
    }

    @Test func drainProgressCountsOnlyPointsThatLeftTheQueue() async {
        let source = FakeLoadingSource()
        source.status = OutboxStatus(
            pendingPoints: 40, queuedOperations: 1, quarantinedOperations: 1, quarantinedPoints: 30)
        let clock = ManualClock()
        let seen = Locked<[OnboardingReadiness.Count?]>([])
        let run = runner(source, clock)
        source.duringDrain = { [unowned run] in
            @MainActor func afterTwoTicks() async {
                let from = clock.sleeps
                let deadline = ContinuousClock.now + .seconds(5)
                while clock.sleeps < from + 2 {
                    guard ContinuousClock.now < deadline else {
                        Issue.record("The readiness runner did not sample the outbox twice.")
                        return
                    }
                    await Task.yield()
                }
                let count = run.readiness.stage(.outbox)?.count
                seen.mutate { $0.append(count) }
            }
            // Five sent, then the other five held: held points have not left the queue.
            source.status = OutboxStatus(pendingPoints: 35, quarantinedOperations: 2, quarantinedPoints: 35)
            await afterTwoTicks()
            // An unread queue is no proof that the rest went.
            source.status = nil
            await afterTwoTicks()
        }
        await run.run()
        #expect(seen.value == [.init(done: 5, total: 10), .init(done: 5, total: 10)])
    }

    @Test func sendAgainNeverConfirmsWhilePointsOfADeletedAreaStayHeld() {
        let partly = OutboxStatus(
            pendingPoints: 3, quarantinedOperations: 1, quarantinedPoints: 3,
            quarantineReasons: [OutboxStatus.deletedAreaCode], deletedAreaPoints: 3)
        #expect(AppModel.sendAgainResult(moved: 1, after: partly) == .heldHere(points: 3))
        #expect(AppModel.sendAgainResult(moved: 1, after: OutboxStatus()) == .accepted)
        #expect(AppModel.sendAgainResult(moved: 0, after: partly) == .nothingMoved)
        #expect(AppModel.sendAgainResult(moved: nil, after: partly) == .failed)
    }

    @Test func aFailedHealthImportIsRetriedFromTryAgain() async {
        let source = FakeLoadingSource()
        source.healthFailure = "Health import failed: locked"
        let clock = ManualClock()
        let run = runner(source, clock)
        await run.run()
        #expect(run.phase == .failed(.health, "Health import failed: locked"))
        #expect(run.readiness.stage(.history)?.state == .done && run.readiness.stage(.outbox)?.state == .done)
        #expect(!source.events.contains("retryHealth"))
        // Try again restarts the import; it finishes after a second.
        clock.onSleep = { _ in source.healthRunning = false }
        await run.run()
        #expect(source.events.filter { $0 == "retryHealth" }.count == 1)
        #expect(run.phase == .ready)
        #expect(run.readiness.stage(.health)?.state == .done)
    }

    @Test func leavingMidRunIsNotAFailureAndTheCountedTimeStaysReal() async {
        let source = FakeLoadingSource()
        source.healthRunning = true
        let clock = ManualClock()
        clock.limit = 3
        let run = runner(source, clock)
        await run.run()
        #expect(run.phase == .working)
        #expect(run.readiness.failure == nil)
        #expect(run.elapsed == .seconds(3))
    }
}
