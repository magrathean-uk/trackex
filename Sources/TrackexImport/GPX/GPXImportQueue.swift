import Foundation

/// How one previewed file's commit ended, as the import of several files sees it.
public enum GPXFileOutcome: Sendable, Equatable {
    /// Every track went in.
    case imported
    /// Cancelled between tracks; the files after it are not started.
    case cancelled
    /// The zones or deletions changed since the preview: this file and the rest are previewed again.
    case stale
    /// The commit failed. Later files are not started, because their previews counted this file's points
    /// as duplicates and committing them now would store points the owner was shown as duplicates.
    case failed
}

/// Where an import of several previewed files stopped, and which files went in whole before that.
public struct GPXQueueResult: Sendable, Equatable {
    /// The files whose every track went in, in order.
    public var imported: [String] = []
    /// The index of the file that stopped the run and how; nil when every file went in.
    public var stoppedAt: Int?
    public var stop: GPXFileOutcome?
    /// Files never started because the run stopped first.
    public var notStarted = 0

    public init() {}
}

/// Commits previewed files one after another and stops at the first that does not go in whole (IMP-12):
/// the previews of later files assumed the earlier ones committed, so no later file commits after one
/// that failed, was cancelled or went stale. A cancel seen before a file starts stops the run there.
public enum GPXImportQueue {
    /// Runs on the caller's actor (`isolation`), so `commit` may use the caller's state.
    public static func run(
        _ fileIDs: [String], isolation: isolated (any Actor)? = #isolation, isCancelled: () -> Bool = { Task.isCancelled },
        commit: (Int) async -> GPXFileOutcome
    ) async -> GPXQueueResult {
        var result = GPXQueueResult()
        for index in fileIDs.indices {
            if isCancelled() {
                result.stoppedAt = index
                result.stop = .cancelled
                result.notStarted = fileIDs.count - index
                return result
            }
            let outcome = await commit(index)
            guard outcome == .imported else {
                result.stoppedAt = index
                result.stop = outcome
                result.notStarted = fileIDs.count - index - 1
                return result
            }
            result.imported.append(fileIDs[index])
        }
        return result
    }
}
