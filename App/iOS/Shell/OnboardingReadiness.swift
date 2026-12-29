import Foundation
import Observation
import TrackexCore
import TrackexImport

// Page 8 of first run, the model (docs/design/DESIGN.md, "First run", page 8): the named stages, which one is
// active, real elapsed time, and when the page is ready, in a long wait or failed. `OnboardingReadiness` is
// pure; `OnboardingReadinessRunner` drives it from an `OnboardingLoadingSource` with an injectable clock.

/// The stages of page 8 and what each shows. Only a figure that is real is ever shown: a fraction exists only
/// while a stage has a known total.
struct OnboardingReadiness: Equatable, Sendable {
    enum StageID: Int, CaseIterable, Sendable {
        case history, health, outbox, tiles

        /// The step as the failure and long-wait words name it.
        var kind: SetupStageKind {
            switch self {
            case .history: .history
            case .health: .health
            case .outbox: .outbox
            case .tiles: .tiles
            }
        }
    }

    enum StageState: Equatable, Sendable {
        case waiting, active, done
        /// Nothing more happens here now, and not because of a failure: Health was locked, or no import started. The
        /// text says what follows.
        case paused(String)
        case failed(String)
    }

    /// A known count of a known total. Never built from a guess.
    struct Count: Equatable, Sendable {
        var done: Int
        var total: Int
    }

    struct Stage: Equatable, Identifiable, Sendable {
        let id: StageID
        var state: StageState = .waiting
        var count: Count?
        /// A real, already-known fact about the stage (days read, points sent); nil when there is none.
        var note: String?

        /// 0 to 1 while the stage is active and its total is known; nil otherwise.
        var fraction: Double? {
            guard state == .active, let count, count.total > 0 else { return nil }
            return min(1, max(0, Double(count.done) / Double(count.total)))
        }

        var title: String {
            switch (id, state) {
            case (.history, .waiting), (.history, .paused): "Read history"
            case (.history, .active): "Reading history"
            case (.history, .done): "History read"
            case (.history, .failed): "History not read"
            case (.health, .waiting): "Import Health routes"
            case (.health, .active): "Importing Health routes"
            case (.health, .done): "Health routes imported"
            case (.health, .paused), (.health, .failed): "Health import paused"
            case (.outbox, .waiting), (.outbox, .paused): "Send waiting points"
            case (.outbox, .active): "Sending waiting points"
            case (.outbox, .done): "Waiting points sent"
            case (.outbox, .failed): "Waiting points not sent"
            case (.tiles, .waiting), (.tiles, .paused): "Refresh map tiles"
            case (.tiles, .active): "Refreshing map tiles"
            case (.tiles, .done): "Map tiles refreshed"
            case (.tiles, .failed): "Map tiles not refreshed"
            }
        }

        var detail: String? {
            switch state {
            case .waiting: return "Queued"
            case let .paused(text), let .failed(text): return text
            case .done: return note
            case .active:
                if let count, count.total > 0 {
                    let unit = id == .health ? "workouts" : "points"
                    return "\(count.done) of \(count.total) \(unit)"
                }
                if let note { return note }
                return id == .health ? "Getting started" : nil
            }
        }

        var symbol: String {
            switch state {
            case .waiting, .paused: "clock"
            case .active: "arrow.triangle.2.circlepath"
            case .done: "checkmark.circle.fill"
            case .failed: "exclamationmark.triangle.fill"
            }
        }

        var tone: OnboardingFactTone {
            switch state {
            case .waiting, .paused: .pending
            case .active: .accent
            case .done: .good
            case .failed: .bad
            }
        }
    }

    /// Where the page stands. `ready` includes "Health is still importing but the wait is long": the page
    /// moves on and the import carries on in the background.
    enum Phase: Equatable, Sendable {
        case working, longWait, ready
        case failed(StageID, String)
    }

    /// In display order: history, Health (only when opted in), outbox, tiles (only when the build has them).
    private(set) var stages: [Stage]

    init(includesHealth: Bool, includesTiles: Bool) {
        stages = StageID.allCases.filter { id in
            switch id {
            case .health: includesHealth
            case .tiles: includesTiles
            case .history, .outbox: true
            }
        }.map { Stage(id: $0) }
    }

    func stage(_ id: StageID) -> Stage? { stages.first { $0.id == id } }

    /// The stage doing work now: the first active one, with the Health import last so that the history read and
    /// the outbox are what the page names first.
    var activeStage: Stage? {
        stages.first { $0.state == .active && $0.id != .health } ?? stages.first { $0.state == .active }
    }

    var includesHealth: Bool { stage(.health) != nil }

    /// True when Health was opted in and has not finished (still running, or failed).
    var healthPending: Bool {
        guard let health = stage(.health) else { return false }
        return health.state != .done
    }

    mutating func begin(_ id: StageID) { update(id) { $0.state = .active } }

    mutating func finish(_ id: StageID, note: String? = nil) {
        update(id) {
            $0.state = .done
            $0.count = nil
            $0.note = note
        }
    }

    /// The stage stops without having failed; `text` says what follows.
    mutating func pause(_ id: StageID, text: String) {
        update(id) {
            $0.state = .paused(text)
            $0.count = nil
        }
    }

    mutating func fail(_ id: StageID, cause: String) {
        update(id) {
            $0.state = .failed(cause)
            $0.count = nil
        }
    }

    /// A known progress, or nil to drop one that is no longer known. `note` replaces the stage's note.
    mutating func setProgress(_ id: StageID, count: Count?, note: String? = nil) {
        update(id) {
            $0.count = count
            $0.note = note
        }
    }

    /// Try again: every failed stage goes back to waiting; done stages are kept. Returns the ones reset.
    @discardableResult
    mutating func resetFailed() -> [StageID] {
        var reset: [StageID] = []
        for index in stages.indices {
            if case .failed = stages[index].state {
                stages[index].state = .waiting
                reset.append(stages[index].id)
            }
        }
        return reset
    }

    /// The first failed stage and its cause.
    var failure: (id: StageID, cause: String)? {
        for stage in stages {
            if case let .failed(cause) = stage.state { return (stage.id, cause) }
        }
        return nil
    }

    /// `elapsed` is the real time shown; `longWait` the wait after which the page explains that history can
    /// finish in the background and stops waiting for Health.
    func phase(elapsed: Duration, longWait: Duration) -> Phase {
        let others = stages.filter { $0.id != .health }
        // A failed stage ends the run (the later ones stay waiting); Health fails only after the rest is done.
        let working = others.contains { $0.state == .active }
        if !working, let failed = others.first(where: { if case .failed = $0.state { true } else { false } }),
           case let .failed(cause) = failed.state {
            return .failed(failed.id, cause)
        }
        if !others.allSatisfy({ $0.state == .done }) { return elapsed >= longWait ? .longWait : .working }
        if let failure { return .failed(failure.id, failure.cause) }
        // The page stays, so the reason is read before the map opens without the routes.
        if case let .paused(text)? = stage(.health)?.state { return .failed(.health, text) }
        if !healthPending { return .ready }
        return elapsed >= longWait ? .ready : .working
    }

    private mutating func update(_ id: StageID, _ change: (inout Stage) -> Void) {
        guard let index = stages.firstIndex(where: { $0.id == id }) else { return }
        change(&stages[index])
    }
}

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
