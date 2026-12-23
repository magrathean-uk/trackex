import Foundation

/// Why a Health import does not start for now. The anchor does not move, so nothing is lost: the routes come in once
/// the reason is gone.
public enum HealthImportHold: Sendable, Hashable {
    /// Sample data is shown.
    case sampleData
    /// The hub cannot undo an import, could not be asked, or is not paired.
    case hub(ImportUndoGate.Verdict)
    /// The zones are not restored or added yet.
    case zones

    /// For the diagnostics log.
    var logText: String {
        switch self {
        case .sampleData: "sample data shown"
        case .hub(.hubTooOld): "hub cannot undo imports"
        case .hub(.notPaired): "no hub paired"
        case .hub: "hub not checked for import undo"
        case .zones: "zones not restored"
        }
    }

    /// The line on the Import screen.
    var note: String {
        switch self {
        case .sampleData: "New workout routes wait while sample data is shown."
        case .hub(.hubTooOld): "New workout routes wait: this hub cannot undo an import. Update the hub."
        case .hub(.notPaired): "New workout routes wait until a hub is paired."
        case .hub: "New workout routes wait until the hub can be reached, to check that it can undo an import."
        case .zones: "New workout routes wait until your zones are restored or added."
        }
    }
}

/// How the automatic Health import stands, for the Import screen: runs it did not start itself leave no other trace
/// there, so one that failed or was held back is kept until a later run succeeds.
public struct HealthAutomaticImport: Sendable, Equatable {
    public private(set) var problem: String?
    /// Whether Health is asked to report new routes in the background; nil until that is known.
    public var delivers: Bool?

    public init() {}

    public mutating func apply(_ outcome: HealthImportOutcome) {
        switch outcome {
        case let .imported(report):
            // A run that was stopped says nothing about the next one.
            guard !report.cancelled, !report.rulesChanged else { return }
            problem = Self.unreadableNote(report)
        case let .deferred(report):
            // Without a hold Health was locked, and the import runs by itself once the phone is unlocked.
            if let hold = report.hold { problem = hold.note }
        case let .failed(message, _):
            problem = "The last import from Health failed, so new workout routes may be missing. \(message)"
        }
    }

    /// The section's footer: what holds new routes back, else whether they arrive by themselves. Nil while there is
    /// nothing certain to say. `worked` is whether Health has handed over a route before.
    public func footer(worked: Bool) -> String? {
        if let problem { return problem }
        guard worked, let delivers else { return nil }
        return delivers ? "New workout routes are added automatically in the background."
            : "Health does not report new workout routes in the background now. Import Health Routes Now adds them."
    }

    /// What the screen's own import says when it was held back.
    public static func deferredNote(_ report: HealthImportReport) -> String {
        report.hold?.note ?? "Health is locked. The import goes on when the phone is unlocked."
    }

    /// The routes a run left out because Health could not read them; nil when there were none.
    public static func unreadableNote(_ report: HealthImportReport) -> String? {
        let count = report.routesUnreadable
        guard count > 0 else { return nil }
        let what = "\(count.formatted()) workout route\(count == 1 ? "" : "s") could not be read from Health"
        let left = count - report.routesToRetry
        if left == 0 { return "\(what). The next import tries \(count == 1 ? "it" : "them") again." }
        return left == count ? "\(what) and \(count == 1 ? "is" : "are") left out."
            : "\(what). \(left.formatted()) of them \(left == 1 ? "is" : "are") left out, the next import tries the rest again."
    }
}

/// How the latest Health import ended, or that none started: what first run shows for its Health step.
public enum HealthImportEnd: Sendable, Equatable {
    case imported
    /// Health was locked; the import goes on by itself once the phone is unlocked.
    case waitsForUnlock
    /// Something else holds it back.
    case heldBack(HealthImportHold)
    case failed
    /// Nothing was imported: no import started, or it was stopped before it was done.
    case notStarted

    public init(_ outcome: HealthImportOutcome) {
        switch outcome {
        case let .imported(report): self = report.cancelled || report.rulesChanged ? .notStarted : .imported
        case let .deferred(report): self = report.hold.map(HealthImportEnd.heldBack) ?? .waitsForUnlock
        case .failed: self = .failed
        }
    }
}
