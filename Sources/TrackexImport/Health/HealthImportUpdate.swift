import Foundation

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
    /// The Health store was inaccessible, or something held the run back (`HealthImportReport.hold`); the anchor is
    /// unchanged and a retry is armed. The report has what was imported before that.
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
