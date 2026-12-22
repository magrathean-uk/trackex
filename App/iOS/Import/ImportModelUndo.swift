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
    /// every upload already queued; tracking and other imports are never touched. The row then shows the
    /// stored state (pending, kept, refused), which is also what it shows after the screen is reopened.
    func undo(_ run: ImportRun) async {
        guard let recorder = runtime.recorder else { return }
        guard undoGuard.begin(run.id) else { return }
        var note: String?
        if undoBlocked {
            undoGuard.finish(run.id, note: ImportUndoText.blockedByImport)
            return
        }
        do {
            let position: HubRecoveryPosition?
            if case let .managed(verified)? = try? await runtime.environment.hub.historyStatus() {
                position = verified
            } else {
                position = nil
            }
            if undoBlocked {
                note = ImportUndoText.blockedByImport
            } else {
                _ = try await ImportUndoRecovery.$position.withValue(position) {
                    try await recorder.undoImport(run.id)
                }
                undoCount += 1
                runtime.requestUpload()
            }
        } catch {
            note = ImportUndoText.failure(run, "\(error.localizedDescription).")
        }
        await refreshRuns()
        undoGuard.finish(run.id, note: note)
    }
}
