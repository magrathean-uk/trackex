import Foundation
import Observation
import TrackexStore

// What the Import screen shows first, what it explains in place, how often it looks again (#308), what a tap on
// Import commits and how far back Recent imports reads. Kept out of the app, so these rules are tested without a
// view or a device.

/// A finished import as one concise result: the headline, and the counts behind it for the person who opens it.
public struct ImportResultSummary: Equatable, Sendable {
    public var title: String
    /// The unit of `read`: "points" for a file, "routes" for Health.
    public var readUnit: String
    public var read: Int
    public var kept: Int
    public var droppedInZone: Int
    public var droppedByTombstone: Int
    public var duplicates: Int
    /// Points another recording of the same trip already covers.
    public var overlapping: Int
    public var skipped: Int
    /// Set when the import was cancelled or stopped part way: how much went in first.
    public var partialNote: String?

    public init(
        title: String, readUnit: String, read: Int, kept: Int, droppedInZone: Int, droppedByTombstone: Int,
        duplicates: Int, overlapping: Int = 0, skipped: Int = 0, partialNote: String? = nil
    ) {
        self.overlapping = overlapping
        self.title = title
        self.readUnit = readUnit
        self.read = read
        self.kept = kept
        self.droppedInZone = droppedInZone
        self.droppedByTombstone = droppedByTombstone
        self.duplicates = duplicates
        self.skipped = skipped
        self.partialNote = partialNote
    }

    /// The preview and the result name the points left out for another recording alike.
    public static let overlappingTitle = "Overlaps a route you already have"

    /// One line: what was added, and the part of the result that is not an addition.
    public var headline: String {
        var parts = ["\(kept.formatted()) \(kept == 1 ? "point" : "points") added"]
        let left = droppedInZone + droppedByTombstone + duplicates + overlapping + skipped
        if left > 0 { parts.append("\(left.formatted()) left out") }
        if partialNote != nil { parts.append("stopped early") }
        return parts.joined(separator: ", ")
    }

    /// The counts behind the headline, in the order the screen lists them.
    public var counts: [(title: String, value: String)] {
        var lines = [
            ("Read (\(readUnit))", read.formatted()),
            ("Kept", kept.formatted()),
            ("Dropped in zones", droppedInZone.formatted()),
            ("Dropped by deletions", droppedByTombstone.formatted()),
            ("Duplicates", duplicates.formatted())
        ]
        if overlapping > 0 { lines.append((Self.overlappingTitle, overlapping.formatted())) }
        if skipped > 0 { lines.append(("Skipped (unusable or inaccurate)", skipped.formatted())) }
        return lines
    }
}

public enum ImportScreenPlan {
    /// Where the screen scrolls to when it opens, or when a blocker is cleared.
    public enum Target: Equatable, Sendable { case zoneGate, health, files }
    public enum Task: Equatable, Sendable { case health, files }

    /// The screen is opened at a task. While the zones are not settled the task's button is off, so the reason
    /// is what is shown; once they are settled the task itself is.
    public static func scrollTarget(wants task: Task?, zonesSettled: Bool) -> Target? {
        guard let task else { return nil }
        if !zonesSettled { return .zoneGate }
        return task == .health ? .health : .files
    }

    /// After a blocker clears, the screen returns to the task it was opened for, once. Nil if it has nothing to do.
    public static func returnTarget(wants task: Task?, wasSettled: Bool, nowSettled: Bool) -> Target? {
        guard task != nil, !wasSettled, nowSettled else { return nil }
        return scrollTarget(wants: task, zonesSettled: true)
    }

    /// The line beside a task's disabled button; nil when the button is available.
    public static func blockedNote(for task: Task, zonesSettled: Bool, sample: Bool = false) -> String? {
        if sample { return "Imports are off while sample data is shown." }
        guard !zonesSettled else { return nil }
        let what = task == .health ? "Importing from Health" : "Importing files"
        return "\(what) waits until your zones are restored or added. See Zones not restored, above."
    }
}

/// How much of the report the screen keeps in memory, and how many results it shows open.
public enum ImportReportWindow {
    /// Older results than this are dropped from the screen; the import runs themselves stay in Recent imports.
    public static let limit = 20

    public static func trimmed<Line>(_ lines: [Line]) -> [Line] {
        lines.count > limit ? Array(lines.prefix(limit)) : lines
    }

    /// The newest result is shown on its own; the others sit under one disclosure.
    public static func split<Line>(_ lines: [Line]) -> (latest: Line?, earlier: [Line]) {
        (lines.first, Array(lines.dropFirst()))
    }
}

/// How often the open screen reads the stored runs and the zone gate again.
public enum ImportRefreshPolicy {
    /// While something can change under the screen: an import or a preview is running, an undo waits for the hub,
    /// or the zone gate is still open.
    public static let activeSeconds = 5.0
    /// Otherwise a slow look, so a change made elsewhere still shows without the screen polling.
    public static let idleSeconds = 60.0

    /// Whether work is in flight: an import, an undo, or a preview still being read. A preview that is only waiting
    /// for Import or Cancel changes nothing, so it does not count.
    @MainActor public static func isWorking(
        healthImporting: Bool, filesImporting: Bool, undoing: Bool, previews: ImportPreviews
    ) -> Bool {
        healthImporting || filesImporting || undoing || previews.healthChecking || previews.fileChecking != nil
    }

    public static func seconds(importActive: Bool, runs: [ImportRun], zonesSettled: Bool) -> Double {
        let undoWaiting = runs.contains { run in
            if case .pending? = run.hubUndo { return true }
            return false
        }
        return importActive || undoWaiting || !zonesSettled ? activeSeconds : idleSeconds
    }
}

/// Whether the phone is kept awake for the screen's own work. Nothing running, previewed, read or undone means it
/// may sleep again, so every way a run can end (finished, cancelled, failed) lands here.
public enum ImportWakePolicy {
    public static func keepsAwake(
        healthImporting: Bool, filesImporting: Bool, healthChecking: Bool, filesChecking: Bool, undoing: Bool
    ) -> Bool {
        healthImporting || filesImporting || healthChecking || filesChecking || undoing
    }
}

/// What a tap on Import commits: the previews on screen at the tap, and only those. The checks before an import
/// suspend, and the owner can cancel and preview something else meanwhile.
public enum ImportConfirmation {
    /// Runs `commit` once `ready` allows it, if the file previews are still the ones shown at the tap.
    @MainActor @discardableResult
    public static func files(
        _ previews: ImportPreviews, ready: @escaping @MainActor () async -> Bool, commit: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        // Read before the task starts, so nothing can change them between the tap and this.
        let confirmed = previews.files.map(\.id)
        return Task { @MainActor in
            guard !confirmed.isEmpty, await ready(),
                  previews.fileChecking == nil, previews.files.map(\.id) == confirmed else { return }
            commit()
        }
    }

    /// The same for the Health preview.
    @MainActor @discardableResult
    public static func health(
        _ previews: ImportPreviews, ready: @escaping @MainActor () async -> Bool,
        commit: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        let confirmed = previews.health
        return Task { @MainActor in
            guard confirmed != nil, await ready(), previews.health == confirmed else { return }
            await commit()
        }
    }
}

/// The import runs under Recent imports: the newest few, and a page more for each "Show More", with no upper end.
/// The store is asked for one run beyond those listed, to know whether there are older ones.
@MainActor
@Observable
public final class ImportRunHistory {
    public static let firstCount = 10
    public static let pageCount = 100

    /// The runs as last read, newest first, including the one beyond the listed ones.
    public private(set) var runs: [ImportRun] = []
    /// True after "Show More" could not read the older runs, until it succeeds.
    public private(set) var olderFailed = false
    private var count = ImportRunHistory.firstCount

    public init() {}

    public var listed: [ImportRun] { Array(runs.prefix(count)) }
    public var hasOlder: Bool { runs.count > count }

    /// Reads the listed runs again; a failed read keeps what is shown.
    public func refresh(from recorder: any ImportRecording) async {
        let asked = count
        // A page shown while this was reading makes the reply too short.
        guard let fresh = try? await recorder.importRuns(limit: asked + 1), asked == count else { return }
        if fresh != runs { runs = fresh }
    }

    /// Lists a page more, once it has been read. After a failure nothing changes, so it can be tried again.
    public func showMore(from recorder: any ImportRecording) async {
        let next = count + Self.pageCount
        do {
            let fresh = try await recorder.importRuns(limit: next + 1)
            // A second tap may have listed this page already.
            guard next > count else { return }
            count = next
            runs = fresh
            olderFailed = false
        } catch {
            if next > count { olderFailed = true }
        }
    }
}
