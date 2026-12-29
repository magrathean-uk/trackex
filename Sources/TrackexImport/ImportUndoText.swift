import Foundation
import TrackexStore

/// What the Import screen says about one run's undo, in one sequence of states: the question before it,
/// the local removal, the queued hub request and what the hub finally did (#309). Undo removes the points
/// from this iPhone at once, then asks the hub; the hub may keep points another import shares or refuse, so
/// no text promises removal "on both sides" until the hub has said so. Pure, so the wording is tested
/// without a view.
public enum ImportUndoText {
    public enum Tone: Sendable, Equatable { case neutral, warning, success, danger }

    public struct State: Sendable, Equatable {
        public var word: String
        public var tone: Tone
        public var text: String
    }

    public static func points(_ count: Int) -> String {
        count == 1 ? "1 point" : "\(count.formatted()) points"
    }

    public static func confirmationTitle(_ run: ImportRun) -> String { "Undo \(run.title)?" }

    /// Names the run and its count, and says the hub is asked afterwards and may keep or refuse.
    public static func confirmationMessage(_ run: ImportRun) -> String {
        let count = run.pointCount
        return "Removes the \(points(count)) this import added from this iPhone now, then asks the hub to remove "
            + (count == 1 ? "it" : "them")
            + ". The hub may keep \(count == 1 ? "it" : "points") that an earlier import also wrote, or refuse the request."
    }

    public static let blockedByImport = "An import is running. Undo it when the import has finished."

    public static func failure(_ run: ImportRun, _ reason: String) -> String {
        "\(run.title) could not be undone: \(reason) Nothing was changed. You can try again."
    }

    public static func keptText(_ count: Int) -> String {
        count == 1
            ? "1 point also belongs to an earlier import and was kept on the hub."
            : "\(count.formatted()) points also belong to an earlier import and were kept on the hub."
    }

    /// The line under a run that did not go in whole and what to do about it; nil for a complete or undone run, for one
    /// from before this was kept, and while an import runs, since the run may be the one still going in. A GPX run
    /// stays marked when one of its points was deleted (#77), so its line does not promise that a retry finishes it.
    public static func incompleteText(for run: ImportRun, importing: Bool) -> String? {
        guard run.completion == .unfinished, run.undone == nil, !importing else { return nil }
        return run.source == .health
            ? "Incomplete: the next Health import adds the rest."
            : "Incomplete: choose the same file again to add missing points. This note may stay."
    }

    /// The row state: from the stored run, so it is the same after the screen is reopened. A run that is
    /// still being undone here shows "Removing" and nothing else.
    public static func state(for run: ImportRun, inFlight: Bool = false) -> State? {
        if inFlight {
            return State(word: "Removing", tone: .neutral, text: "Removing the points from this iPhone.")
        }
        switch run.hubUndo {
        case nil:
            return nil
        case .pending?:
            return State(
                word: "Pending", tone: .warning,
                text: "Removed from this iPhone. The hub has not confirmed the removal yet. "
                    + "It may keep points that an earlier import also wrote.")
        case .done? where run.hubKept > 0:
            return State(word: "Undone", tone: .success, text: "Removed from this iPhone. " + keptText(run.hubKept))
        case .done?:
            return State(word: "Undone", tone: .success, text: "Removed from this iPhone and the hub.")
        case .refused(let code)?:
            // One held operation marks the run, while others may have been acknowledged: never say what the hub holds.
            let reason = code == "history_recovery_changed"
                ? "Hub history changed before the removal could be verified."
                : "At least one removal request was refused (\(code))."
            return State(
                word: "Unconfirmed", tone: .danger,
                text: "Removed from this iPhone. Removal from the hub is not fully confirmed. " + reason)
        }
    }
}

/// Which runs are being undone now, so a second tap on a run cannot start a competing undo and a note for
/// one run is never shown on another.
public struct ImportUndoGuard: Sendable, Equatable {
    public private(set) var inFlight: Set<Int64> = []
    public private(set) var notes: [Int64: String] = [:]

    public init() {}

    /// True when the caller may start; false when this run is already being undone.
    public mutating func begin(_ id: Int64) -> Bool {
        guard inFlight.insert(id).inserted else { return false }
        notes[id] = nil
        return true
    }

    public mutating func finish(_ id: Int64, note: String? = nil) {
        inFlight.remove(id)
        notes[id] = note
    }

    public func isUndoing(_ id: Int64) -> Bool { inFlight.contains(id) }
    public func note(for id: Int64) -> String? { notes[id] }
}
