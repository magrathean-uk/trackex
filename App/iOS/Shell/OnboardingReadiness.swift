import Foundation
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
