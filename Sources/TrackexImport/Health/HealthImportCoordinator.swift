import Foundation
import TrackexCore

public enum HealthImportTrigger: String, Sendable {
    case launch
    case backgroundDelivery = "health-background-delivery"
    case protectedDataAvailable = "protected-data-available"
    case manual
}

public enum HealthImportOutcome: Sendable, Hashable {
    /// The run ended or was cancelled (`cancelled` set); the report has what it imported.
    case imported(HealthImportReport)
    /// The Health store was inaccessible; the anchor is unchanged and a retry is armed.
    case deferred
    /// The run stopped on an error; the report has what was imported before it.
    case failed(String, HealthImportReport)
}

/// What the coordinator tells the screen about run `run`: it has started, how far it has got, and
/// how it ended (imported, cancelled, deferred or failed). Runs are numbered from 1 in the order they
/// start, whatever started them.
public struct HealthImportUpdate: Sendable, Hashable {
    public enum Event: Sendable, Hashable {
        case started
        case progress(HealthImportProgress)
        case finished(HealthImportOutcome)
    }

    public var run: Int
    public var event: Event

    public init(run: Int, _ event: Event) {
        self.run = run
        self.event = event
    }

    public var progress: HealthImportProgress? { if case let .progress(p) = event { p } else { nil } }
    public var outcome: HealthImportOutcome? { if case let .finished(o) = event { o } else { nil } }
    public var finished: Bool { outcome != nil }
}

public typealias HealthProgressTracker = ImportRunTracker<HealthImportProgress>

extension ImportRunTracker where Progress == HealthImportProgress {
    public mutating func apply(_ update: HealthImportUpdate) {
        switch update.event {
        case .started: start(update.run)
        case let .progress(step): progress(update.run, step)
        case .finished: finish(update.run)
        }
    }
}

/// Runs the Health route import at launch, on every background delivery and when protected data
/// becomes available again. Runs never overlap; a trigger that arrives during a run causes one more.
public actor HealthImportCoordinator {
    public static let protectedDataName: Notification.Name = {
        #if canImport(UIKit)
        return Notification.Name("UIApplicationProtectedDataDidBecomeAvailable")
        #else
        return Notification.Name("TrackexProtectedDataDidBecomeAvailable")
        #endif
    }()

    private let importer: HealthRouteImporter
    private let source: any HealthRouteSource
    private let diagnostics: (any DiagnosticsLog)?
    private let center: NotificationCenter
    private let protectedDataName: Notification.Name
    /// The runs in flight: one task that runs a trigger and then every rerun queued meanwhile. A
    /// cancelled one is finished business: it only completes its current commit, and a trigger that
    /// arrives meanwhile starts a new one that waits for it.
    private struct Active {
        let token: Int
        let task: Task<HealthImportOutcome, Never>
        var cancelled = false
    }

    private var active: Active?
    private var rerun: HealthImportTrigger?
    private var tokens = 0
    /// First-time setup (registering background delivery) is running, and whether Cancel was tapped.
    private var settingUp = false
    private var setupCancelled = false
    private var observer: (any NSObjectProtocol)?
    private var updates: (@Sendable (HealthImportUpdate) -> Void)?
    private var runCount = 0
    /// Test seam: told of every trigger as `run` receives it, before it queues or starts anything.
    private var triggerObserver: (@Sendable (HealthImportTrigger) -> Void)?

    public init(
        source: any HealthRouteSource, importer: HealthRouteImporter, diagnostics: (any DiagnosticsLog)? = nil,
        center: NotificationCenter = .default, protectedDataName: Notification.Name = HealthImportCoordinator.protectedDataName
    ) {
        self.source = source
        self.importer = importer
        self.diagnostics = diagnostics
        self.center = center
        self.protectedDataName = protectedDataName
    }

    /// Receives the start, progress and outcome of every run (any trigger); it must return at once.
    /// Set it before `launch()` to see the first run.
    public func setProgressHandler(_ handler: (@Sendable (HealthImportUpdate) -> Void)?) {
        updates = handler
    }

    func observeTriggers(_ observer: (@Sendable (HealthImportTrigger) -> Void)?) {
        triggerObserver = observer
    }

    /// Called once per process launch (background relaunches included): registers background delivery,
    /// watches for protected data and runs one import. A cancel while registering drops that import.
    @discardableResult
    public func launch() async -> HealthImportOutcome {
        observer = center.addObserver(forName: protectedDataName, object: nil, queue: nil) { [weak self] _ in
            Task { await self?.run(.protectedDataAvailable) }
        }
        settingUp = true
        setupCancelled = false
        do {
            try await source.startBackgroundDelivery { [weak self] finished in
                Task {
                    await self?.run(.backgroundDelivery)
                    finished()
                }
            }
        } catch {
            log(.wake, .launch, ["error": .string(String(describing: error)), "stage": .string("register")])
        }
        settingUp = false
        if setupCancelled {
            setupCancelled = false
            log(.wake, .launch, ["result": .string("cancelled"), "stage": .string("register")])
            return .imported(Self.notStarted)
        }
        return await run(.launch)
    }

    /// A trigger that arrives during a run asks for one more run and returns only once that work has
    /// finished, with the outcome of the last run, so a background delivery is never told "finished"
    /// while the import it triggered is still queued and a manual caller sees the real result. During
    /// a cancelled run it starts a fresh one after it instead.
    @discardableResult
    public func run(_ trigger: HealthImportTrigger) async -> HealthImportOutcome {
        triggerObserver?(trigger)
        if let active, !active.cancelled {
            rerun = trigger
            return await active.task.value
        }
        tokens += 1
        let token = tokens
        let previous = active?.task
        let task = Task { await self.drain(trigger, token: token, after: previous) }
        active = Active(token: token, task: task)
        return await task.value
    }

    /// Stops the runs in flight after the current commit and drops any queued rerun; during first-time
    /// setup, drops the import that would follow it. Routes already committed stay (and are skipped by
    /// the next run); the cancelled run reports how many. No effect when nothing is running.
    public func cancel() {
        if settingUp { setupCancelled = true }
        rerun = nil
        active?.cancelled = true
        active?.task.cancel()
    }

    /// Waits for the cancelled runs before it, then runs `trigger` and every queued rerun unless
    /// cancelled. Clears `active` with no suspension after the last look at `rerun`, so a trigger can
    /// never queue behind a run that has already stopped.
    private func drain(
        _ trigger: HealthImportTrigger, token: Int, after previous: Task<HealthImportOutcome, Never>?
    ) async -> HealthImportOutcome {
        _ = await previous?.value
        var outcome = HealthImportOutcome.imported(Self.notStarted)
        if isLive(token) {
            outcome = await runOnce(trigger)
            while isLive(token), let next = rerun {
                rerun = nil
                outcome = await runOnce(next)
            }
        }
        if active?.token == token {
            active = nil
            rerun = nil
        }
        return outcome
    }

    private func isLive(_ token: Int) -> Bool {
        guard let active else { return false }
        return active.token == token && !active.cancelled
    }

    /// The report of an import cancelled before it started.
    private static var notStarted: HealthImportReport {
        var report = HealthImportReport()
        report.cancelled = true
        return report
    }

    private func runOnce(_ trigger: HealthImportTrigger) async -> HealthImportOutcome {
        runCount += 1
        let number = runCount
        updates?(HealthImportUpdate(run: number, .started))
        let outcome = await importOnce(trigger, run: number)
        updates?(HealthImportUpdate(run: number, .finished(outcome)))
        return outcome
    }

    private func importOnce(_ trigger: HealthImportTrigger, run number: Int) async -> HealthImportOutcome {
        let updates = updates
        if trigger == .backgroundDelivery { log(.launch, trigger, [:]) }
        let clock = ContinuousClock()
        let started = clock.now
        let (report, error) = await importer.importRoutes {
            updates?(HealthImportUpdate(run: number, .progress($0)))
        }
        if let error {
            if let error = error as? HealthImportError, error == .storeInaccessible {
                log(.wake, trigger, ["result": .string("deferred"), "error": .string("store inaccessible")])
                return .deferred
            }
            log(.wake, trigger, [
                "result": .string("failed"), "error": .string(String(describing: error)),
                "routes": .int(report.routesImported), "stored": .int(report.stored)
            ])
            return .failed(error.localizedDescription, report)
        }
        let elapsed = (clock.now - started) / .milliseconds(1) / 1000
        if report.routesImported > 0 {
            log(.import, trigger, [
                "workouts": .int(report.routesImported), "points": .int(report.pointsRead),
                "stored": .int(report.stored), "seconds": .double((elapsed * 10).rounded() / 10)
            ])
        }
        log(.wake, trigger, [
            "result": .string(report.cancelled ? "cancelled" : "imported"), "routes": .int(report.routesImported),
            "stored": .int(report.stored), "anchor_advanced": .bool(report.anchorAdvanced)
        ])
        return .imported(report)
    }

    private func log(_ kind: DiagnosticsKind, _ trigger: HealthImportTrigger, _ extra: [String: DiagnosticsValue]) {
        var fields = extra
        fields["reason"] = .string(trigger.rawValue)
        fields["feature"] = .string("health-import")
        diagnostics?.record(DiagnosticsEvent(kind: kind, fields: fields))
    }
}
