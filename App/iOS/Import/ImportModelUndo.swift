import Foundation
import TrackexCore
import TrackexImport
import TrackexStore

/// The recent imports and "Undo import" (IMP-12, DEC-058).
extension ImportModel {
    /// Undo waits while an import runs, so it never races the commits of the run it would undo.
    var undoBlocked: Bool { healthRunning || fileRunning || runtime.recorder == nil }

    /// Reads the newest import runs again.
    func refreshRuns() async {
        guard let recorder = runtime.recorder, let fresh = try? await recorder.importRuns(limit: 10) else { return }
        if fresh != runs { runs = fresh }
    }

    /// Removes the import's points from the phone at once and queues the hub delete of their keys behind
    /// every upload already queued; tracking and other imports are never touched.
    func undo(_ run: ImportRun) async {
        guard let recorder = runtime.recorder else { return }
        guard !undoBlocked else {
            undoNote = "An import is running. Undo it when the import has finished."
            return
        }
        do {
            let position: HubRecoveryPosition?
            if case let .managed(verified)? = try? await runtime.environment.hub.historyStatus() {
                position = verified
            } else {
                position = nil
            }
            guard !undoBlocked else {
                undoNote = "An import is running. Undo it when the import has finished."
                return
            }
            let removed = try await ImportUndoRecovery.$position.withValue(position) {
                try await recorder.undoImport(run.id)
            }
            undoCount += 1
            runtime.requestUpload()
            undoNote = "Removed \(removed.formatted()) point\(removed == 1 ? "" : "s") of \(run.title) from this iPhone. "
                + "The hub removes them when Trackex next reaches it."
        } catch {
            undoNote = "The import could not be undone: \(error.localizedDescription)"
        }
        await refreshRuns()
    }
}
