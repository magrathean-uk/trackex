import Foundation
import TrackexCore
import TrackexStore

/// The preview before a GPX import: `prepare` works out what committing a file would do, writing
/// nothing, and `importPlan` commits exactly that.
extension GPXImporter {
    /// Reads and parses the file and works out what importing it would do now, writing nothing; the plan
    /// keeps the parsed tracks, so `importPlan` commits exactly what was previewed without reading the file
    /// again. A cancelled task stops between tracks with `CancellationError`.
    public func prepare(at url: URL, fileID: String, previewer: any ImportPreviewing) async throws -> GPXImportPlan {
        var seen: Set<StoredPointKey> = []
        return try await prepare(at: url, fileID: fileID, previewer: previewer, seen: &seen)
    }

    /// `prepare` for one of several files previewed together: `seen` holds the keys the earlier files would
    /// store (they count as duplicates here, as they would when the files are committed in order) and gets
    /// this file's keys added.
    public func prepare(
        at url: URL, fileID: String, previewer: any ImportPreviewing, seen: inout Set<StoredPointKey>
    ) async throws -> GPXImportPlan {
        try await prepare(Self.read(url), fileID: fileID, previewer: previewer, seen: &seen)
    }

    public func prepare(_ data: Data, fileID: String, previewer: any ImportPreviewing) async throws -> GPXImportPlan {
        var seen: Set<StoredPointKey> = []
        return try await prepare(data, fileID: fileID, previewer: previewer, seen: &seen)
    }

    public func prepare(
        _ data: Data, fileID: String, previewer: any ImportPreviewing, seen: inout Set<StoredPointKey>
    ) async throws -> GPXImportPlan {
        let parsed = try Self.parseCounting(data, utcOffsetMinutes: utcOffsetMinutes)
        return try await Self.plan(fileID: fileID, parsed: parsed, previewer: previewer, seen: &seen)
    }

    /// The plans previewed again in order, sharing one duplicate set, under the zones and deletions in force
    /// now: what `importPlan` asks for when they changed since the preview. Nothing is read from the files.
    public func refreshed(_ plans: [GPXImportPlan], previewer: any ImportPreviewing) async throws -> [GPXImportPlan] {
        var seen: Set<StoredPointKey> = []
        var result: [GPXImportPlan] = []
        for plan in plans {
            result.append(try await Self.plan(fileID: plan.fileID, parsed: plan.parsed, previewer: previewer, seen: &seen))
        }
        return result
    }

    /// The revision goes first: a zone or deletion changed during the dry run makes the plan stale.
    private static func plan(
        fileID: String, parsed: Parsed, previewer: any ImportPreviewing, seen: inout Set<StoredPointKey>
    ) async throws -> GPXImportPlan {
        let revision = try await previewer.rulesRevision()
        var tally = ImportPreviewTally(seen: seen)
        for (index, points) in parsed.tracks.enumerated() {
            try Task.checkCancellation()
            try await tally.add(points, origin: origin(fileID, index), skipped: 0, previewer: previewer)
        }
        seen = tally.seen
        var preview = tally.preview
        preview.skipped = parsed.skipped
        return GPXImportPlan(fileID: fileID, parsed: parsed, preview: preview, revision: revision)
    }

    /// Commits a prepared file, as `importFile` does, under the zones and deletions it was previewed with.
    /// Before each block of points the store's revision is checked against the plan's; when it differs nothing more is
    /// committed and the summary has `rulesChanged` set, so the caller previews again (`refreshed`) and asks
    /// for a second confirmation.
    public func importPlan(
        _ plan: GPXImportPlan, checkingWith previewer: any ImportPreviewing,
        progress: (@Sendable (GPXImportProgress) -> Void)? = nil
    ) async throws -> GPXImportSummary {
        try await commit(plan.parsed, fileID: plan.fileID, progress: progress, rules: plan.revision) {
            try await previewer.rulesRevision() == plan.revision
        }
    }
}

/// A parsed GPX file and what importing it would do, from `GPXImporter.prepare`. Dropping it leaves nothing
/// behind; `GPXImporter.importPlan` commits it.
public struct GPXImportPlan: Sendable {
    public let fileID: String
    let parsed: GPXImporter.Parsed
    public let preview: ImportPreview
    /// The zones and deletions the preview was worked out under.
    let revision: StoreRulesRevision
}
