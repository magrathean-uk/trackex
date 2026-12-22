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
            case (.history, .waiting): "Read history"
            case (.history, .active): "Reading history"
            case (.history, .done): "History read"
            case (.history, .failed): "History not read"
            case (.health, .waiting): "Import Health routes"
            case (.health, .active): "Importing Health routes"
            case (.health, .done): "Health routes imported"
            case (.health, .failed): "Health import paused"
            case (.outbox, .waiting): "Send waiting points"
            case (.outbox, .active): "Sending waiting points"
            case (.outbox, .done): "Waiting points sent"
            case (.outbox, .failed): "Waiting points not sent"
            case (.tiles, .waiting): "Refresh map tiles"
            case (.tiles, .active): "Refreshing map tiles"
            case (.tiles, .done): "Map tiles refreshed"
            case (.tiles, .failed): "Map tiles not refreshed"
            }
        }

        var detail: String? {
            switch state {
            case .waiting: return "Queued"
            case let .failed(cause): return cause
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
            case .waiting: "clock"
            case .active: "arrow.triangle.2.circlepath"
            case .done: "checkmark.circle.fill"
            case .failed: "exclamationmark.triangle.fill"
            }
        }

        var tone: OnboardingFactTone {
            switch state {
            case .waiting: .pending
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
        if !healthPending { return .ready }
        return elapsed >= longWait ? .ready : .working
    }

    /// "00:24"; "1:02:03" from an hour.
    static func elapsedText(_ elapsed: Duration) -> String {
        let seconds = max(0, Int(elapsed.components.seconds))
        let (hours, minutes, rest) = (seconds / 3600, seconds % 3600 / 60, seconds % 60)
        let pair = { (value: Int) in value < 10 ? "0\(value)" : "\(value)" }
        return hours > 0 ? "\(hours):\(pair(minutes)):\(pair(rest))" : "\(pair(minutes)):\(pair(rest))"
    }

    static func historyNote(days: Int) -> String {
        switch days {
        case 0: "No history yet"
        case 1: "1 day"
        default: "\(days) days"
        }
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
    @ObservationIgnored private var outboxTotal: Int?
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
    }

    /// Runs until ready or failed, or until the task is cancelled (leaving the page is not a failure). Call it
    /// again after a failure: only the failed and waiting stages run again.
    func run() async {
        guard !running else { return }
        running = true
        defer { running = false }
        attemptStart = uptime()
        let healthFailed = readiness.stage(.health).map { if case .failed = $0.state { true } else { false } } ?? false
        readiness.resetFailed()
        if healthFailed {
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
        await source.drainOutbox()
        try Task.checkCancellation()
        let after = OutboxReadiness(await source.readOutboxStatus())
        if let cause = after.failureCause {
            readiness.fail(.outbox, cause: cause)
            return false
        }
        let note = waiting > 0 ? "\(waiting) points sent" : (before == .unknown ? "Queue is empty" : "Nothing was waiting")
        readiness.finish(.outbox, note: note)
        return true
    }

    private static func waitingPoints(_ status: OutboxStatus?) -> Int { status?.pendingPoints ?? 0 }

    // MARK: Live values

    /// Reads the live values (elapsed time, the Health import, the queue) into the model and sets the phase.
    private func refresh() {
        elapsed = accrued + (uptime() - attemptStart)
        refreshHealth()
        if let total = outboxTotal, readiness.stage(.outbox)?.state == .active {
            let left = Self.waitingPoints(source.outboxStatus)
            readiness.setProgress(.outbox, count: .init(done: min(total, max(0, total - left)), total: total))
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
            readiness.finish(.health)
        }
    }
}
