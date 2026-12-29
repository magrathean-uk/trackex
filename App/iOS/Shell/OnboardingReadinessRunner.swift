import Foundation
import Observation
import TrackexCore
import TrackexImport

/// Runs the stages against a source and keeps `readiness`, `elapsed` and `phase` current. Time comes from the
/// injected `uptime` and `sleep`, so a test moves the clock by hand.
@MainActor
@Observable
final class OnboardingReadinessRunner {
    /// After this the page says history can finish in the background and stops waiting for a Health import.
    static let defaultLongWait: Duration = .seconds(45)
    static let defaultTick: Duration = .seconds(1)

    private(set) var readiness: OnboardingReadiness
    private(set) var elapsed: Duration = .zero
    private(set) var phase: OnboardingReadiness.Phase = .working

    @ObservationIgnored private let source: any OnboardingLoadingSource
    @ObservationIgnored private let uptime: @MainActor () -> Duration
    @ObservationIgnored private let sleep: @MainActor (Duration) async throws -> Void
    @ObservationIgnored private let longWait: Duration
    @ObservationIgnored private let tick: Duration
    @ObservationIgnored private var accrued: Duration = .zero
    @ObservationIgnored private var attemptStart: Duration = .zero
    /// The points the running drain can send, and all it started with (held points included).
    @ObservationIgnored private var outboxTotal: Int?
    @ObservationIgnored private var outboxStart = 0
    @ObservationIgnored private var running = false

    init(source: any OnboardingLoadingSource, uptime: (@MainActor () -> Duration)? = nil,
         sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         longWait: Duration = OnboardingReadinessRunner.defaultLongWait,
         tick: Duration = OnboardingReadinessRunner.defaultTick) {
        self.source = source
        if let uptime {
            self.uptime = uptime
        } else {
            let origin = ContinuousClock.now
            self.uptime = { origin.duration(to: ContinuousClock.now) }
        }
        self.sleep = sleep
        self.longWait = longWait
        self.tick = tick
        readiness = OnboardingReadiness(
            includesHealth: Self.healthOptedIn(source), includesTiles: source.tileRefreshAvailable)
        if readiness.includesHealth { readiness.begin(.health) }
    }

    /// Health is part of page 8 only when it was started on page 7 (running, or already failed) or an import
    /// is under way from any trigger.
    static func healthOptedIn(_ source: any OnboardingLoadingSource) -> Bool {
        source.healthImportRunning || source.healthImportProgress != nil || source.healthImportFailure != nil
            || (source as? any OnboardingHealthEndSource)?.healthImportEnd?.waits == true
    }

    /// Runs until ready or failed, or until the task is cancelled (leaving the page is not a failure). Call it
    /// again after a failure: only the failed and waiting stages run again.
    func run() async {
        guard !running else { return }
        running = true
        defer { running = false }
        attemptStart = uptime()
        let healthStopped = switch readiness.stage(.health)?.state {
        case .failed?, .paused?: true
        default: false
        }
        readiness.resetFailed()
        if healthStopped {
            readiness.begin(.health)
            await source.retryHealthImport()
        }
        let stagesTask = Task { await self.runStages() }
        defer { stagesTask.cancel() }
        while !Task.isCancelled {
            refresh()
            switch phase {
            case .ready, .failed:
                accrued = elapsed
                return
            case .working, .longWait:
                do { try await sleep(tick) } catch { return }
            }
        }
        accrued = elapsed
    }

    // MARK: Stages

    private func runStages() async {
        var order: [OnboardingReadiness.StageID] = [.history, .outbox]
        if readiness.stage(.tiles) != nil { order.append(.tiles) }
        for id in order where readiness.stage(id)?.state == .waiting {
            readiness.begin(id)
            do {
                guard try await work(id) else { return }
            } catch is CancellationError {
                return
            } catch {
                readiness.fail(id, cause: ConnectionTest.classify(error).detail)
                return
            }
        }
    }

    /// Runs one stage; false when it failed and recorded why (the later stages then stay waiting).
    private func work(_ id: OnboardingReadiness.StageID) async throws -> Bool {
        switch id {
        case .history:
            let days = try await source.readHistory()
            readiness.finish(.history, note: OnboardingReadiness.historyNote(days: days))
        case .outbox:
            return try await drain()
        case .tiles:
            try await source.refreshTiles()
            readiness.finish(.tiles)
        case .health:
            break
        }
        return true
    }

    /// Done only when the queue read afterwards is genuinely empty: an unreadable queue and one holding refused
    /// points each fail with their own cause, so neither reads as "nothing was waiting".
    private func drain() async throws -> Bool {
        let before = OutboxReadiness(source.outboxStatus)
        let waiting = Self.waitingPoints(source.outboxStatus)
        outboxTotal = waiting > 0 ? waiting : nil
        outboxStart = source.outboxStatus?.pendingPoints ?? 0
        await source.drainOutbox()
        try Task.checkCancellation()
        let after = OutboxReadiness(await source.readOutboxStatus())
        if let cause = after.failureCause {
            readiness.fail(.outbox, cause: cause)
            return false
        }
        // A queue of deletions alone has no waiting points, but something was sent.
        let note = waiting > 0 ? "\(waiting) points sent" : (before == .empty ? "Nothing was waiting" : "Queue is empty")
        readiness.finish(.outbox, note: note)
        return true
    }

    /// Held points are still stored as pending, but a drain does not send them.
    private static func waitingPoints(_ status: OutboxStatus?) -> Int {
        guard let status else { return 0 }
        return max(0, status.pendingPoints - status.quarantinedPoints)
    }

    // MARK: Live values

    /// Reads the live values (elapsed time, the Health import, the queue) into the model and sets the phase.
    private func refresh() {
        elapsed = accrued + (uptime() - attemptStart)
        refreshHealth()
        // Sent points leave the queue; newly held ones stay in it. An unread queue changes nothing.
        if let total = outboxTotal, let status = source.outboxStatus, readiness.stage(.outbox)?.state == .active {
            let sent = outboxStart - status.pendingPoints
            readiness.setProgress(.outbox, count: .init(done: min(total, max(0, sent)), total: total))
        }
        phase = readiness.phase(elapsed: elapsed, longWait: longWait)
    }

    private func refreshHealth() {
        guard let health = readiness.stage(.health) else { return }
        if source.healthImportRunning {
            if health.state != .active { readiness.begin(.health) }
            let progress = source.healthImportProgress
            readiness.setProgress(
                .health,
                count: progress.flatMap { $0.total > 0 ? OnboardingReadiness.Count(done: $0.done, total: $0.total) : nil })
        } else if let cause = source.healthImportFailure {
            if case .failed = health.state { return }
            readiness.fail(.health, cause: cause)
        } else if health.state == .active {
            endHealth()
        }
    }

    /// The import is over, or a retry started none: done only when it did import. A source that does not say how the
    /// import ended is taken at its word, as before.
    private func endHealth() {
        guard let source = source as? any OnboardingHealthEndSource else { return readiness.finish(.health) }
        // The end is reported a moment after the run stops being shown; until then the stage stays active.
        guard let end = source.healthImportEnd else { return }
        if let text = end.onboardingText {
            readiness.pause(.health, text: text)
        } else {
            readiness.finish(.health)
        }
    }
}
