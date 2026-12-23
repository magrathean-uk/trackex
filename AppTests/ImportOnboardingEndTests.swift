import Foundation
import Testing
import TrackexCore
import TrackexImport
@testable import Trackex

/// Page 8 of first run when the Health import did not bring the routes in: it says so instead of ticking the step.
@MainActor
private final class EndingSource: OnboardingLoadingSource, OnboardingHealthEndSource {
    var healthImportRunning = true
    var healthImportProgress: HealthImportProgress?
    var healthImportFailure: String?
    var healthImportEnd: HealthImportEnd?
    /// What Try Again does.
    var onRetry: @MainActor (EndingSource) -> Void = { _ in }
    private(set) var retries = 0

    var outboxStatus: OutboxStatus? { OutboxStatus() }
    func readHistory() async throws -> Int { 3 }
    func drainOutbox() async {}
    func retryHealthImport() async {
        retries += 1
        onRetry(self)
    }

    func end(_ end: HealthImportEnd) {
        healthImportRunning = false
        healthImportEnd = end
    }
}

@MainActor
private final class TickingClock {
    var now = Duration.zero
}

@Suite @MainActor struct ImportOnboardingEndTests {
    /// Runs page 8 with an import that ends with `end` after one tick.
    private func finished(_ source: EndingSource, _ end: HealthImportEnd) async -> OnboardingReadinessRunner {
        let clock = TickingClock()
        let runner = OnboardingReadinessRunner(
            source: source, uptime: { clock.now },
            sleep: {
                clock.now += $0
                if source.healthImportRunning { source.end(end) }
                await Task.yield()
            })
        await runner.run()
        return runner
    }

    @Test func aDeferredImportSaysItContinuesAfterUnlocking() async {
        let runner = await finished(EndingSource(), .waitsForUnlock)
        let text = "Continues when the phone is unlocked"
        #expect(runner.phase == .failed(.health, text))
        #expect(runner.readiness.stage(.health)?.title == "Health import paused")
        #expect(runner.readiness.stage(.health)?.detail == text)
    }

    @Test func anImportThatWentInIsDone() async {
        let runner = await finished(EndingSource(), .imported)
        #expect(runner.phase == .ready)
        #expect(runner.readiness.stage(.health)?.title == "Health routes imported")
    }

    @Test func aRetryThatStartsNothingIsNotAFinishedImport() async {
        let source = EndingSource()
        let runner = await finished(source, .waitsForUnlock)
        source.onRetry = { $0.healthImportEnd = .notStarted }
        await runner.run()
        #expect(source.retries == 1)
        guard case .failed(.health, _) = runner.phase else {
            Issue.record("a retry that started nothing was taken for an import: \(runner.phase)")
            return
        }
        #expect(runner.readiness.stage(.health)?.state != .done)

        source.onRetry = { $0.healthImportEnd = .imported }
        await runner.run()
        #expect(source.retries == 2 && runner.phase == .ready)
    }

    @Test func anImportDeferredBeforeThePageOpensIsStillShown() {
        let source = EndingSource()
        source.end(.waitsForUnlock)
        #expect(OnboardingReadinessRunner.healthOptedIn(source))
        source.end(.notStarted)
        #expect(!OnboardingReadinessRunner.healthOptedIn(source))
    }
}
