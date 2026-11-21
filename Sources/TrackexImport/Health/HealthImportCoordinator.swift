import Foundation
import TrackexCore

public enum HealthImportTrigger: String, Sendable {
    case launch
    case backgroundDelivery = "health-background-delivery"
    case protectedDataAvailable = "protected-data-available"
    case manual
}

public enum HealthImportOutcome: Sendable, Equatable {
    case imported(HealthImportReport)
    /// The Health store was inaccessible; the anchor is unchanged and a retry is armed.
    case deferred
    case failed(String)
}

/// What the coordinator tells the screen: progress of run `run`, or that the run has ended (imported,
/// deferred or failed). Runs are numbered from 1 in the order they start.
public struct HealthImportUpdate: Sendable, Hashable {
    public var run: Int
    public var progress: HealthImportProgress?
    public var finished: Bool

    public init(run: Int, progress: HealthImportProgress? = nil, finished: Bool = false) {
        self.run = run
        self.progress = progress
        self.finished = finished
    }
}

/// The progress to show, from updates that may arrive out of order (each hops to the main actor on its
/// own task): nothing of a run that has finished, and never a step back within a run.
public struct HealthProgressTracker: Sendable, Hashable {
    public private(set) var shown: HealthImportProgress?
    /// How many runs have ended (imported, deferred or failed), whatever started them: the signal for
    /// screens that must read the new data once a run is over.
    public private(set) var finishedRuns = 0
    private var shownRun = 0
    private var finishedRun = 0

    public init() {}

    public mutating func apply(_ update: HealthImportUpdate) {
        if update.finished {
            finishedRuns += 1
            finishedRun = max(finishedRun, update.run)
            if shownRun <= finishedRun { shown = nil }
            return
        }
        guard update.run > finishedRun, update.run >= shownRun, let progress = update.progress else { return }
        if update.run == shownRun, let current = shown, current.done > progress.done { return }
        shownRun = update.run
        shown = progress.done < progress.total ? progress : nil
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
    private var inFlight: Task<HealthImportOutcome, Never>?
    private var rerun: HealthImportTrigger?
    private var observer: (any NSObjectProtocol)?
    private var updates: (@Sendable (HealthImportUpdate) -> Void)?
    private var runCount = 0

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

    /// Receives the progress of every run (any trigger) as routes finish, and one finished update per
    /// run whatever its outcome; it must return at once. Set it before `launch()` to see the first run.
    public func setProgressHandler(_ handler: (@Sendable (HealthImportUpdate) -> Void)?) {
        updates = handler
    }

    /// Called once per process launch (background relaunches included): registers background delivery,
    /// watches for protected data and runs one import.
    @discardableResult
    public func launch() async -> HealthImportOutcome {
        observer = center.addObserver(forName: protectedDataName, object: nil, queue: nil) { [weak self] _ in
            Task { await self?.run(.protectedDataAvailable) }
        }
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
        return await run(.launch)
    }

    /// A trigger that arrives during a run asks for one more run and returns only once that work has
    /// finished, with the outcome of the last run, so a background delivery is never told "finished"
    /// while the import it triggered is still queued and a manual caller sees the real result.
    @discardableResult
    public func run(_ trigger: HealthImportTrigger) async -> HealthImportOutcome {
        if let inFlight {
            rerun = trigger
            return await inFlight.value
        }
        let task = Task { await self.drain(trigger) }
        inFlight = task
        return await task.value
    }

    /// Stops the run in flight at the next route boundary and drops any queued rerun. Routes already
    /// committed stay (and are skipped by the next run); the cancelled run reports how many. No effect
    /// when nothing is running.
    public func cancel() {
        rerun = nil
        inFlight?.cancel()
    }

    /// Runs `trigger`, then every queued rerun. Clears `inFlight` with no suspension after the last
    /// look at `rerun`, so a trigger can never queue behind a run that has already stopped.
    private func drain(_ trigger: HealthImportTrigger) async -> HealthImportOutcome {
        var outcome = await runOnce(trigger)
        while let next = rerun, !Task.isCancelled {
            rerun = nil
            outcome = await runOnce(next)
        }
        if Task.isCancelled { rerun = nil }
        inFlight = nil
        return outcome
    }

    private func runOnce(_ trigger: HealthImportTrigger) async -> HealthImportOutcome {
        runCount += 1
        let number = runCount
        let outcome = await importOnce(trigger, run: number)
        updates?(HealthImportUpdate(run: number, finished: true))
        return outcome
    }

    private func importOnce(_ trigger: HealthImportTrigger, run number: Int) async -> HealthImportOutcome {
        let updates = updates
        if trigger == .backgroundDelivery { log(.launch, trigger, [:]) }
        let clock = ContinuousClock()
        let started = clock.now
        do {
            let report = try await importer.run { updates?(HealthImportUpdate(run: number, progress: $0)) }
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
        } catch HealthImportError.storeInaccessible {
            log(.wake, trigger, ["result": .string("deferred"), "error": .string("store inaccessible")])
            return .deferred
        } catch {
            log(.wake, trigger, ["result": .string("failed"), "error": .string(String(describing: error))])
            return .failed(error.localizedDescription)
        }
    }

    private func log(_ kind: DiagnosticsKind, _ trigger: HealthImportTrigger, _ extra: [String: DiagnosticsValue]) {
        var fields = extra
        fields["reason"] = .string(trigger.rawValue)
        fields["feature"] = .string("health-import")
        diagnostics?.record(DiagnosticsEvent(kind: kind, fields: fields))
    }
}
