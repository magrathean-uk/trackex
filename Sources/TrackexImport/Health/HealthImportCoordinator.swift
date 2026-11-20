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
    private var progress: (@Sendable (HealthImportProgress) -> Void)?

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

    /// Receives the progress of every run (any trigger) as routes finish; it must return at once.
    public func setProgressHandler(_ handler: (@Sendable (HealthImportProgress) -> Void)?) {
        progress = handler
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

    /// Runs `trigger`, then every queued rerun. Clears `inFlight` with no suspension after the last
    /// look at `rerun`, so a trigger can never queue behind a run that has already stopped.
    private func drain(_ trigger: HealthImportTrigger) async -> HealthImportOutcome {
        var outcome = await runOnce(trigger)
        while let next = rerun {
            rerun = nil
            outcome = await runOnce(next)
        }
        inFlight = nil
        return outcome
    }

    private func runOnce(_ trigger: HealthImportTrigger) async -> HealthImportOutcome {
        if trigger == .backgroundDelivery { log(.launch, trigger, [:]) }
        let clock = ContinuousClock()
        let started = clock.now
        do {
            let report = try await importer.run(progress: progress)
            let elapsed = (clock.now - started) / .milliseconds(1) / 1000
            if report.routesImported > 0 {
                log(.import, trigger, [
                    "workouts": .int(report.routesImported), "points": .int(report.pointsRead),
                    "stored": .int(report.stored), "seconds": .double((elapsed * 10).rounded() / 10)
                ])
            }
            log(.wake, trigger, [
                "result": .string("imported"), "routes": .int(report.routesImported),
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
