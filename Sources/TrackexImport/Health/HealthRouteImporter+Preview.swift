import Foundation
import TrackexCore
import TrackexStore

/// The preview of a Health import, and the run its confirmation starts.
extension HealthRouteImporter {
    /// What a run would import now, writing nothing: the routes added since the stored anchor that are
    /// not recorded as imported, read `concurrency` at a time and checked against the store in the batch's
    /// order. Neither the anchor nor the route record changes. The plan names those routes, so
    /// `importRoutes(of:)` commits exactly them. A cancelled task throws `CancellationError` at once; reads
    /// still outstanding are cancelled and, if they do not stop, abandoned. `progress` counts routes read of
    /// the routes to read.
    public func preview(
        with previewer: any ImportPreviewing, progress: (@Sendable (HealthImportProgress) -> Void)? = nil
    ) async throws -> HealthImportPlan {
        // The revision goes first: a zone or deletion changed during the dry run makes the plan stale.
        let revision = try await previewer.rulesRevision()
        let anchor = try await state.healthAnchor()
        try Task.checkCancellation()
        let source = source
        let batch = try await abandoningOnCancel { try await source.routes(since: anchor) }
        var pending: [UUID] = []
        for id in batch.routeIDs where try await !state.isRouteImported(id) {
            pending.append(id)
        }
        progress?(HealthImportProgress(done: 0, total: pending.count, pointsRead: 0))
        var tally = ImportPreviewTally()
        var done = 0
        var unreadable: [UnreadableRoute] = []
        try await readRoutes(pending) { id, read in
            switch read {
            case let .success(route):
                let (offset, assumed) = try await route.offset(recordedIn: previewer, else: utcOffsetMinutes)
                let (points, skipped) = Self.sanitised(route.points, offset: offset)
                try await tally.add(points, origin: .health(routeID: id.uuidString), skipped: skipped, previewer: previewer)
                if assumed, !points.isEmpty { tally.addAssumedZone() }
            case let .failure(error):
                unreadable.append(UnreadableRoute(id: id, error: error))
                tally.addUnreadable()
            }
            done += 1
            progress?(HealthImportProgress(done: done, total: pending.count, pointsRead: tally.preview.points))
        }
        // As in a run: several routes and not one readable is Health's trouble, not theirs.
        if unreadable.count > 1, unreadable.count == pending.count, let first = unreadable.first { throw first.error }
        var plan = HealthImportPlan(preview: tally.preview, routeIDs: pending, anchor: anchor, newAnchor: batch.newAnchor)
        plan.rules = PreviewRules(revision: revision, previewer: previewer)
        return plan
    }

    /// Imports exactly the routes of a confirmed preview, whatever has arrived in Health since: routes that
    /// arrived later wait for the next run. Before each route, and again inside each route's write transaction, the
    /// store's rules revision is checked against the preview's; when it differs nothing more is committed and the
    /// report has `rulesChanged` set. A previewed route another run has imported meanwhile is skipped and counted
    /// in `routesAlreadyImported`. The anchor
    /// moves to the preview's only when every previewed route is in and no other run has moved it, so nothing
    /// after it is ever skipped.
    public func importRoutes(
        of plan: HealthImportPlan, progress: (@Sendable (HealthImportProgress) -> Void)? = nil
    ) async -> (report: HealthImportReport, error: (any Error)?) {
        var report = HealthImportReport()
        var failure: (any Error)?
        do {
            var pending: [UUID] = []
            for id in plan.routeIDs {
                report.routesSeen += 1
                if try await state.isRouteImported(id) {
                    report.routesAlreadyImported += 1
                } else {
                    pending.append(id)
                }
            }
            try await importPending(
                pending, into: &report, progress: progress, rules: plan.rules)
            if !report.cancelled, !report.rulesChanged, report.routesToRetry == 0, plan.newAnchor != plan.anchor,
               try await state.healthAnchor() == plan.anchor {
                try await state.setHealthAnchor(plan.newAnchor)
                report.anchorAdvanced = true
            }
        } catch {
            failure = error
        }
        if report.stored > 0 { requestUpload?() }
        return (report, failure)
    }
}
