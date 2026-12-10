import Foundation
import Synchronization
import TrackexCore

public enum HealthImportTrigger: String, Sendable {
    case launch
    case backgroundDelivery = "health-background-delivery"
    case protectedDataAvailable = "protected-data-available"
    case manual
    /// A hub was paired: a catch-up the unpaired gate deferred runs now (review round 3).
    case paired = "hub-paired"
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
        /// A confirmed preview: the run imports exactly its routes, and no other trigger joins it.
        var plan: HealthImportPlan?
        /// Told when the run starts (a confirmed preview records its confirmation then).
        var onStart: (@Sendable () -> Void)?
    }

    /// The run executing.
    private var current: Slot?
    /// Its number, as the screen shows it.
    private var currentRun: Int?
    /// The runs queued behind it, in order. A trigger that arrives meanwhile joins the last one when that
    /// is a plain run, so they share one fresh query that starts once the runs before it have ended,
    /// cancelled or not; behind a confirmed preview's run it queues a run of its own.
    private var queued: [Slot] = []
    /// True while enablement is in flight or after it has succeeded.
    private var registered = false
    private var registration: Task<Void, any Error>?
    private var stopped = false
    private var slots = 0
    /// First-time setup (registering background delivery) is running, and whether Cancel was tapped.
    private var settingUp = false
    private var setupCancelled = false
    private var observer: (any NSObjectProtocol)?
    private var updates: (@Sendable (HealthImportUpdate) -> Void)?
    private var runCount = 0
    /// Test seam: told of every trigger as `run` receives it, before it queues or starts anything.
    private var triggerObserver: (@Sendable (HealthImportTrigger) -> Void)?
    /// The zone gate (DEC-055): while it is shut every run defers without reading Health, so the anchor does
    /// not move and nothing is lost. Nil runs ungated.
    private let zonesSettled: (@Sendable () async -> Bool)?
    /// Told of every Health background delivery as it arrives, before anything else runs: such a delivery
    /// can be the only wake a running app gets, so the shell runs its Location check on it (R1-ALERTS). The
    /// delivery reports completion only once the check has returned or `wakeLimit` has passed, so iOS does
    /// not suspend the app with the check half done (R1-ALERTS round 4).
    private let wake: (@Sendable () async -> Void)?
    private let wakeLimit: Duration

    public init(
        source: any HealthRouteSource, importer: HealthRouteImporter, diagnostics: (any DiagnosticsLog)? = nil,
        center: NotificationCenter = .default, protectedDataName: Notification.Name = HealthImportCoordinator.protectedDataName,
        zonesSettled: (@Sendable () async -> Bool)? = nil, wake: (@Sendable () async -> Void)? = nil,
        wakeLimit: Duration = .seconds(5)
    ) {
        self.zonesSettled = zonesSettled
        self.wake = wake
        self.wakeLimit = wakeLimit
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
        settingUp = true
        setupCancelled = false
        await registerBackgroundDelivery()
        settingUp = false
        if setupCancelled {
            setupCancelled = false
            log(.wake, .launch, ["result": .string("cancelled"), "stage": .string("register")])
            return .imported(Self.notStarted)
        }
        return await run(.launch)
    }

    /// A hub was paired. Nil, running nothing, unless Health importing was already confirmed.
    @discardableResult
    public func hubPaired(healthConfirmed: Bool) async -> HealthImportOutcome? {
        guard healthConfirmed else { return nil }
        return await run(.paired)
    }

    /// Registers background delivery and watches for protected data, once per process, without running an
    /// import itself: what a confirmed preview's first run calls once it has started.
    public func registerBackgroundDelivery() async {
        guard !registered, !stopped else { return }
        registered = true
        if observer == nil {
            observer = center.addObserver(forName: protectedDataName, object: nil, queue: nil) { [weak self] _ in
                Task { await self?.run(.protectedDataAvailable) }
            }
        }
        let source = source
        let registration = Task { [weak self] in
            try await source.startBackgroundDelivery { [weak self] finished in
                Task {
                    // The Location check runs beside the import; completion waits for both (the check bounded).
                    let woke = Task { await self?.wakeShell() }
                    await self?.run(.backgroundDelivery)
                    await woke.value
                    finished()
                }
            }
        }
        self.registration = registration
        do {
            try await registration.value
        } catch {
            registered = false
            log(.wake, .launch, ["error": .string(String(describing: error)), "stage": .string("register")])
        }
        self.registration = nil
    }

    /// Imports exactly the routes of a confirmed preview (`HealthRouteImporter.importRoutes(of:)`) as a
    /// manual run of its own, after the runs already started or queued. `onStart` is called when the run
    /// starts, before it reads anything; a run that never starts never calls it.
    @discardableResult
    public func run(confirmed plan: HealthImportPlan, onStart: @escaping @Sendable () -> Void) async -> HealthImportOutcome {
        triggerObserver?(.manual)
        return await start(.manual, plan: plan, onStart: onStart)
    }

    /// A trigger that arrives during a run joins the one run queued behind it and returns only once that
    /// run has finished, with its outcome, so a background delivery is never told "finished" while the
    /// import it triggered is still queued (even when the run before it is cancelled) and a manual caller
    /// sees the real result.
    @discardableResult
    public func run(_ trigger: HealthImportTrigger) async -> HealthImportOutcome {
        guard !stopped else { return .imported(Self.notStarted) }
        triggerObserver?(trigger)
        if var waiting = queued.last, waiting.plan == nil {
            waiting.trigger = trigger
            queued[queued.count - 1] = waiting
            return await waiting.task.value
        }
        return await start(trigger, plan: nil, onStart: nil)
    }

    /// Starts a run now, or queues it behind the last run started or queued.
    private func start(
        _ trigger: HealthImportTrigger, plan: HealthImportPlan?, onStart: (@Sendable () -> Void)?
    ) async -> HealthImportOutcome {
        guard !stopped else { return .imported(Self.notStarted) }
        slots += 1
        let id = slots
        if let previous = queued.last?.task ?? current?.task {
            let task = Task {
                _ = await previous.value
                return await self.startQueued(id)
            }
            queued.append(Slot(id: id, task: task, trigger: trigger, plan: plan, onStart: onStart))
            return await task.value
        }
        let task = Task { await self.execute(id, trigger, plan: plan, onStart: onStart) }
        current = Slot(id: id, task: task, trigger: trigger, plan: plan, onStart: onStart)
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
        guard let slot = queued.first, slot.id == id else { return .imported(Self.notStarted) }
        queued.removeFirst()
        current = slot
        return await execute(id, slot.trigger, plan: slot.plan, onStart: slot.onStart)
    }

    /// Runs one import and clears `current` with no suspension after it, so a trigger that arrives
    /// later starts a new run or joins the queued one, never a run that has ended.
    private func execute(
        _ id: Int, _ trigger: HealthImportTrigger, plan: HealthImportPlan?, onStart: (@Sendable () -> Void)?
    ) async -> HealthImportOutcome {
        // The zone gate is read before `onStart`, so a deferred run consumes no preview and confirms nothing; a
        // preview whose zones or deletions changed since confirms nothing either (the run then imports nothing).
        let zonesOpen = await zonesSettled?() ?? true
        let rulesUnchanged = if zonesOpen { await plan?.rulesUnchanged() ?? true } else { false }
        if stopped {
            if current?.id == id { current = nil }
            return .imported(Self.notStarted)
        }
        if rulesUnchanged { onStart?() }
        let outcome = await runOnce(trigger, plan: plan, zonesOpen: zonesOpen)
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

    private func runOnce(_ trigger: HealthImportTrigger, plan: HealthImportPlan?, zonesOpen: Bool) async -> HealthImportOutcome {
        runCount += 1
        let number = runCount
        currentRun = number
        updates?(HealthImportUpdate(run: number, .started))
        let outcome = await importOnce(trigger, plan: plan, run: number, zonesOpen: zonesOpen)
        updates?(HealthImportUpdate(run: number, .finished(outcome)))
        return outcome
    }

    private func importOnce(
        _ trigger: HealthImportTrigger, plan: HealthImportPlan?, run number: Int, zonesOpen: Bool
    ) async -> HealthImportOutcome {
        let updates = updates
        if trigger == .backgroundDelivery { log(.launch, trigger, [:]) }
        if !zonesOpen {
            log(.wake, trigger, ["result": .string("deferred"), "error": .string("zones not restored")])
            return .deferred(HealthImportReport())
        }
        let clock = ContinuousClock()
        let started = clock.now
        let progress: @Sendable (HealthImportProgress) -> Void = { updates?(HealthImportUpdate(run: number, .progress($0))) }
        let (report, error) = if let plan {
            await importer.importRoutes(of: plan, progress: progress)
        } else {
            await importer.importRoutes(progress: progress)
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

extension HealthImportCoordinator {
    /// Cancels the active import and drops every queued trigger, returning after the last commit.
    public func stop() async {
        stopped = true
        if let observer { center.removeObserver(observer); self.observer = nil }
        updates = nil
        let running = current?.task
        running?.cancel()
        queued.forEach { $0.task.cancel() }
        queued = []
        _ = await running?.value
        _ = await registration?.result
    }

    /// Runs the shell's wake (its Location check) and returns when it has, or after `wakeLimit`.
    private func wakeShell() async {
        guard !stopped, let wake else { return }
        let limit = wakeLimit
        let once = WakeOnce()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            once.set(continuation)
            Task {
                await wake()
                once.resume()
            }
            Task {
                try? await Task.sleep(for: limit)
                once.resume()
            }
        }
    }
}

/// Resumes a continuation once, from whichever of two tasks gets there first.
private final class WakeOnce: Sendable {
    private let state = Mutex<CheckedContinuation<Void, Never>?>(nil)

    func set(_ continuation: CheckedContinuation<Void, Never>) { state.withLock { $0 = continuation } }

    func resume() { state.withLock { $0.take() }?.resume() }
}
