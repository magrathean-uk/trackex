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
    /// The Health store was inaccessible; the anchor is unchanged and a retry is armed. The report has
    /// what was imported before that.
    case deferred(HealthImportReport)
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
/// becomes available again. Runs never overlap; triggers that arrive during a run cause one more.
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
    /// A run, started or queued. Every trigger is answered by one run: the one it starts, or the queued
    /// one it joins. Each run is a task of its own, so a cancel reaches that run only.
    private struct Slot {
        let id: Int
        let task: Task<HealthImportOutcome, Never>
        var trigger: HealthImportTrigger
    }

    /// The run executing.
    private var current: Slot?
    /// Its number, as the screen shows it.
    private var currentRun: Int?
    /// The one run queued behind it: every trigger that arrives meanwhile joins it, so they share one
    /// fresh query that starts once the current run has ended, cancelled or not.
    private var queued: Slot?
    private var slots = 0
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

    /// A trigger that arrives during a run joins the one run queued behind it and returns only once that
    /// run has finished, with its outcome, so a background delivery is never told "finished" while the
    /// import it triggered is still queued (even when the run before it is cancelled) and a manual caller
    /// sees the real result.
    @discardableResult
    public func run(_ trigger: HealthImportTrigger) async -> HealthImportOutcome {
        triggerObserver?(trigger)
        if var waiting = queued {
            waiting.trigger = trigger
            queued = waiting
            return await waiting.task.value
        }
        slots += 1
        let id = slots
        if let previous = current?.task {
            let task = Task {
                _ = await previous.value
                return await self.startQueued(id)
            }
            queued = Slot(id: id, task: task, trigger: trigger)
            return await task.value
        }
        let task = Task { await self.execute(id, trigger) }
        current = Slot(id: id, task: task, trigger: trigger)
        return await task.value
    }

    /// Stops run `number` (the run the screen shows) after its current commit; the run queued behind it
    /// still runs its own query. A cancel for a run that is no longer executing does nothing, so it never
    /// stops a newer run. With no number (the screen shows no run yet) it stops the run executing and,
    /// during first-time setup, drops the import that would follow it. Routes already committed stay
    /// (and are skipped by the next run); the cancelled run reports how many.
    public func cancel(run number: Int? = nil) {
        if let number {
            guard number == currentRun else { return }
        } else if settingUp {
            setupCancelled = true
        }
        current?.task.cancel()
    }

    /// Makes the queued run current once the run before it has ended, then runs it.
    private func startQueued(_ id: Int) async -> HealthImportOutcome {
        guard let slot = queued, slot.id == id else { return .imported(Self.notStarted) }
        queued = nil
        current = slot
        return await execute(id, slot.trigger)
    }

    /// Runs one import and clears `current` with no suspension after it, so a trigger that arrives
    /// later starts a new run or joins the queued one, never a run that has ended.
    private func execute(_ id: Int, _ trigger: HealthImportTrigger) async -> HealthImportOutcome {
        let outcome = await runOnce(trigger)
        if current?.id == id {
            current = nil
            currentRun = nil
        }
        return outcome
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
        currentRun = number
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
                log(.wake, trigger, [
                    "result": .string("deferred"), "error": .string("store inaccessible"),
                    "routes": .int(report.routesImported), "stored": .int(report.stored)
                ])
                return .deferred(report)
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
