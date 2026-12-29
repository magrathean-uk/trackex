import Foundation
import TrackexCore
import TrackexImport
import TrackexStore

/// The GPX files: preview, Import and Cancel.
extension ImportModel {
    /// Reads and previews the picked files as one task that `cancelFilePreview()` can stop; the previews
    /// wait for Import or Cancel and nothing is written before Import.
    func selectFiles(_ result: Result<[URL], Error>) {
        guard !refusedForSample() else { return }
        errors = []
        fileNote = nil
        let urls: [URL]
        switch result {
        case let .success(picked): urls = picked
        case let .failure(failure):
            errors.append("The file could not be opened: \(failure.localizedDescription)")
            return
        }
        guard let previewer = runtime.previewer else { return errors.append(Self.noPreviewError) }
        previews.startFiles(
            urls, sink: runtime.sink, previewer: previewer,
            failed: { [weak self] in self?.errors.append($0) },
            finished: { [weak self] cancelled in
                if cancelled { self?.fileNote = Self.cancelledPreviewNote }
                self?.updateIdleTimer()
            })
        updateIdleTimer()
    }

    /// Cancel on the file previews (or while they are read): the parsed files are dropped, nothing written.
    func cancelFilePreview() {
        if previews.cancelFiles() { fileNote = Self.cancelledPreviewNote }
    }

    /// Import on the file previews: commits exactly the previewed files. While an import is being undone the previews
    /// stay for a later Import.
    func confirmFiles() {
        guard !refusedForSample() else { return }
        guard !undoRunning else {
            fileNote = Self.undoRunningNote
            return
        }
        // `startImport` refuses while files are importing, so the previews must not be taken then.
        guard !fileRunning else { return }
        guard let previewer = runtime.previewer else { return errors.append(Self.noPreviewError) }
        let plans = previews.takeFiles()
        guard !plans.isEmpty else { return }
        startImport(plans, previewer: previewer)
    }

    /// Imports the plans in order as one task that `cancelFiles()` can stop, and stops at the first file that
    /// does not go in whole (`GPXImportQueue`). When the zones or deletions changed since the preview, the file
    /// in hand and the files after it are previewed again and shown for a second confirmation instead of being
    /// committed under counts the owner did not see; after a failure the files after it are not started.
    private func startImport(_ plans: [GPXImportPlan], previewer: any ImportPreviewing) {
        guard !fileRunning, !undoRunning else { return }
        if !runtime.sampleOn { TrackexTelemetry.noteGPXImportUsed() }
        fileCancelling = false
        fileText = "Importing files"
        updateIdleTimer()
        fileTask = Task {
            // Leaving the app gives the import a while longer; past that it is listed as incomplete.
            let time = BackgroundTime(name: "gpx-import")
            defer { time.end() }
            let result = await GPXImportQueue.run(plans.map(\.fileID)) { index in
                await importFile(plans[index], previewer: previewer)
            }
            fileText = nil
            fileCancelling = false
            if let index = result.stoppedAt {
                fileNote = Self.stopNote(result, file: plans[index].fileID)
                if result.stop == .stale { previewAgain(Array(plans[index...]), previewer: previewer) }
            }
            updateIdleTimer()
            await refreshRuns()
        }
    }

    /// Shows `stale` again, previewed under the zones and deletions in force now, for a second Import.
    private func previewAgain(_ stale: [GPXImportPlan], previewer: any ImportPreviewing) {
        previews.refreshFiles(
            stale, sink: runtime.sink, previewer: previewer,
            failed: { [weak self] in self?.errors.append("The files could not be checked again: \($0)") },
            finished: { [weak self] cancelled in
                if cancelled { self?.fileNote = Self.cancelledPreviewNote }
                self?.updateIdleTimer()
            })
    }

    /// Commits one plan through a sink of its own, so the file is one import run that can be undone.
    private func importFile(_ plan: GPXImportPlan, previewer: any ImportPreviewing) async -> GPXFileOutcome {
        fileText = "Importing \(plan.fileID)"
        fileRuns += 1
        let run = fileRuns
        fileTracker.start(run)
        defer { fileTracker.finish(run) }
        let sink = runtime.recorder?.importSink(.gpx, title: plan.fileID) ?? runtime.sink
        let importer = GPXImporter(sink: sink)
        let progress: @Sendable (GPXImportProgress) -> Void = { [weak self] step in
            Task { @MainActor [weak self] in self?.fileTracker.progress(run, step) }
        }
        var outcome = GPXFileOutcome.imported
        do {
            let s = try await importer.importPlan(plan, checkingWith: previewer, progress: progress)
            let current = !s.rulesChanged
            if s.rulesChanged {
                outcome = .stale
            } else if s.cancelled {
                outcome = .cancelled
            }
            if s.pointsDone > 0 || current {
                var line = ImportReportLine(
                    title: plan.fileID, read: s.parsedPoints, readUnit: "points", kept: s.receipt.stored,
                    droppedInZone: s.receipt.droppedInZone, droppedByTombstone: s.receipt.droppedByTombstone,
                    duplicates: s.receipt.duplicates, overlapping: s.overlappingPoints, skipped: s.skippedPoints)
                if s.cancelled {
                    line.cancelledNote = "Cancelled after \(s.pointsDone.formatted()) of \(s.parsedPoints.formatted()) points. "
                        + "Importing the file again adds the rest."
                } else if s.rulesChanged {
                    line.cancelledNote = "Stopped after \(s.pointsDone.formatted()) of \(s.parsedPoints.formatted()) points, "
                        + "because the zones or deletions changed."
                }
                addReport(line)
            }
        } catch {
            errors.append("\(plan.fileID): \(error.localizedDescription)")
            outcome = .failed
        }
        // Points committed before a failure stay, so ask for the upload either way: once per file.
        runtime.requestUpload()
        return outcome
    }
}
