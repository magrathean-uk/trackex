import Foundation
import GRDB
import TrackexCore

public enum OutboxOperationKind: Sendable, Hashable {
    case batch
    case delete(DeletionTarget)
    /// The hub delete of an import undo (DEC-058): the keys of the import run's points, in chunks of at
    /// most 1000 per operation (`PhoneStore.undoKeys(operation:)`).
    case undoImport(Int64)
}

public enum OutboxOperationState: String, Sendable, Hashable {
    case queued
    case inFlight = "in_flight"
    case acknowledged
    case quarantined
}

/// One row of the outbox FIFO (interface 8), ordered by `id`.
public struct OutboxOperation: Sendable, Hashable {
    public var id: Int64
    public var kind: OutboxOperationKind
    public var state: OutboxOperationState
    /// Pending-upload rows assigned to a batch; 0 for a delete.
    public var pointCount: Int
    /// Points removed from the phone store by a delete; nil for a batch.
    public var localDeleted: Int?
    /// `n` of the hub's `{"deleted": n}` for an acknowledged delete; nil otherwise.
    public var hubDeleted: Int?
    /// The hub's error code for a quarantined operation; nil otherwise.
    public var errorCode: String?
}

/// Pending-upload rows and outbox operations. Sending, retry and quarantine policy belong to the
/// `Outbox` implementation in TrackexHubClient; these are the store transactions it runs.
extension PhoneStore {
    /// Every point with a pending-upload row, in commit order.
    public func pendingPoints() async throws -> [Point] {
        try await writer.read { db in
            let points = try Row.fetchAll(db, sql: """
                SELECT \(PointRows.columns) FROM point JOIN pending_upload ON pending_upload.point_id = point.id
                ORDER BY point.id
                """).map(PointRows.point)
            return try WatchPrivacyGapRows.apply(to: points, db)
        }
    }

    /// The newest `limit` pending-upload points, in commit order: what the map draws on top of the tiles,
    /// bounded so an offline import of millions of points is never read for a draw.
    public func recentPendingPoints(limit: Int) async throws -> [Point] {
        try await writer.read { db in
            let points = try Row.fetchAll(db, sql: """
                SELECT \(PointRows.columns) FROM point JOIN pending_upload ON pending_upload.point_id = point.id
                ORDER BY point.id DESC LIMIT ?
                """, arguments: [max(0, limit)]).map(PointRows.point).reversed()
            return try WatchPrivacyGapRows.apply(to: Array(points), db)
        }
    }

    /// The pending-upload points of one local day, in commit order (uses the `point_day` index).
    public func pendingPoints(on day: LocalDay) async throws -> [Point] {
        try await writer.read { db in
            let points = try Row.fetchAll(db, sql: """
                SELECT \(PointRows.columns) FROM point JOIN pending_upload ON pending_upload.point_id = point.id
                WHERE point.day = ? ORDER BY point.id
                """, arguments: [day.description]).map(PointRows.point)
            return try WatchPrivacyGapRows.apply(to: points, db)
        }
    }

    /// The points of one batch operation, in commit order, each import point with its run's token.
    public func batchPoints(_ id: Int64) async throws -> [Point] {
        try await writer.read { db in try Self.batchUpload(id, db) }
    }

    /// The one handoff of a batch to a transport (round 4 blocker 1). Runs `body` with the batch's points as they
    /// stand (and the watch install of each watch point, as `batchUpload`) holding the store's write lock; `body`
    /// creates the transport's task (the in-process request or the background upload) with them, and the batch is
    /// marked handed off in the same transaction. A zone write therefore either commits first, and the recheck here
    /// withdraws a fix it covers before the read, or commits after, and finds the batch handed off with its transport
    /// already holding the points. Whatever held the batch before has finished (a failed send, a lost task, an earlier
    /// process), so its mark is cleared before the recheck. No deletion or import undo commits between the read and
    /// the task either (DEC-060). Synchronous on purpose: nothing can suspend between the read and the task.
    public func withCurrentBatch<T>(
        _ id: Int64, _ body: ([Point]) throws -> T
    ) throws -> T {
        try withCurrentBatchAndWatchGaps(id) { points, _ in try body(points) }
    }

    /// Reads the gap markers and their matching safe carrier points under the handoff write lock.
    public func withCurrentBatchAndWatchGaps<T>(
        _ id: Int64, _ body: ([Point], [WatchPrivacyGap]) throws -> T
    ) throws -> T {
        let nowMs = clock().storeMilliseconds
        return try writer.write { db in
            try Self.openLandingWindow(id, nowMs: nowMs, db)
            try db.execute(sql: "UPDATE outbox_operation SET handed_off = 0 WHERE id = ?", arguments: [id])
            try Self.withdrawCovered(batch: id, db)
            try Self.breakStoredSuccessors(of: id, db)
            let points = try Self.batchUpload(id, db)
            let gaps = try WatchPrivacyGapRows.pending(for: points, db)
            let submitted = Array(gaps.prefix(Contract.maxOverlandFeatures))
            let result = try body(points, submitted)
            try Self.markHandedOff(id, db)
            return result
        }
    }

    public func managedInputPosition(for batch: Int64) async throws -> HubRecoveryPosition? {
        try await writer.read { db in try ManagedInputRows.position(for: batch, db) }
    }

    public func managedInputAttempt(for batch: Int64) async throws -> ManagedInputAttempt? {
        try await writer.read { db in try ManagedInputRows.attempt(for: batch, db) }
    }

    public func withCurrentBatchAndInput<T>(
        _ id: Int64,
        _ body: (
            [Point], [WatchPrivacyGap], HubRecoveryPosition?, ManagedInputAttempt?,
            (ManagedInputAttempt) throws -> Void
        ) throws -> T
    ) throws -> T {
        let nowMs = clock().storeMilliseconds
        return try writer.write { db in
            try Self.openLandingWindow(id, nowMs: nowMs, db)
            try db.execute(sql: "UPDATE outbox_operation SET handed_off = 0 WHERE id = ?", arguments: [id])
            try Self.withdrawCovered(batch: id, db)
            try Self.breakStoredSuccessors(of: id, db)
            let points = try Self.batchUpload(id, db)
            let pending = try WatchPrivacyGapRows.pending(for: points, db)
            let gaps = Array(pending.prefix(Contract.maxOverlandFeatures))
            let position = try ManagedInputRows.position(for: id, db)
            let previous = try ManagedInputRows.attempt(for: id, db)
            let reserve: (ManagedInputAttempt) throws -> Void = { attempt in
                try ManagedInputRows.reserve(
                    attempt, batch: id, points: points, gaps: gaps, position: position, nowMs: nowMs, db)
            }
            let result = try body(points, gaps, position, previous, reserve)
            try Self.markHandedOff(id, db)
            return result
        }
    }

    /// A preliminary handoff decision; the transport reads again inside the handoff transaction.
    public func watchPrivacyGapsForBatch(_ id: Int64) async throws -> [WatchPrivacyGap] {
        try await writer.read { db in try WatchPrivacyGapRows.pending(for: Self.batchRows(id, db), db) }
    }

    /// A transport that finished without the hub confirming the batch (a failed in-process send, a background task that
    /// failed or got no reply, a failed unverified resend): no transport holds it now, so a zone written before the
    /// retry withdraws a covered fix from it. A fix the transport did deliver stays on the hub, as one acknowledged
    /// before the zone would.
    /// `mayLand` is false only when the hub answered the request or it was never sent; otherwise the request may still
    /// land (`openLandingWindow`).
    public func releaseHandoff(_ id: Int64, mayLand: Bool = true) async throws {
        let nowMs = clock().storeMilliseconds
        try await writer.write { db in
            if mayLand { try Self.openLandingWindow(id, nowMs: nowMs, db) }
            try db.execute(sql: "UPDATE outbox_operation SET handed_off = 0 WHERE id = ? AND state = 'in_flight'", arguments: [id])
        }
    }

    /// At the start of a process: an in-flight batch counts as handed off only while a background task of `live`
    /// holds it. An earlier process's in-process request ended with that process, and a background task that is
    /// gone delivered nothing this process can still be told about.
    public func settleHandoffs(live: Set<Int64>) async throws {
        let nowMs = clock().storeMilliseconds
        try await writer.write { db in
            try Self.openLegacyWindows(nowMs: nowMs, db)
            let ended = try Int64.fetchAll(db, sql: "SELECT id FROM outbox_operation WHERE state = 'in_flight' AND handed_off = 1")
            for id in ended where !live.contains(id) {
                try Self.openLandingWindow(id, nowMs: nowMs, db)
            }
            try db.execute(sql: "UPDATE outbox_operation SET handed_off = 0 WHERE state = 'in_flight'")
            for id in live {
                try db.execute(sql: "UPDATE outbox_operation SET handed_off = 1 WHERE id = ? AND state = 'in_flight'", arguments: [id])
            }
        }
    }

    /// Right before a handoff, in its transaction: a fix any active zone covers is withdrawn from the batch handed off.
    /// A fix a zone write spared while its batch was out, and that came back (a failed send, a refused batch split or
    /// sent again), is caught here instead of by that zone write. Only this batch is read (round 4 medium 2).
    private static func withdrawCovered(batch id: Int64, _ db: Database) throws {
        try ZoneCoverage.withdrawUploads(inside: try GRDBZoneStore.circles(db), batch: id, db)
    }

    /// How long a request may still land on the hub after its transport ended without a reply (#91). The hub commits a
    /// request once it has read the whole body, within its 5 s database busy timeout; two minutes is wide margin for a
    /// slow hub, short enough that a delete held behind it does not keep live points waiting long.
    public static let landingWindow: TimeInterval = 120

    /// A transport that held the batch ended without the hub confirming its request, which may still land: a delete
    /// queued behind the batch is confirmed only by a reply received after `landingWindow` from now
    /// (`acknowledgeDelete`). Nothing when no transport held it.
    static func openLandingWindow(_ id: Int64, nowMs: Int64, _ db: Database) throws {
        let until = nowMs + Int64(landingWindow * 1000)
        try db.execute(sql: """
            UPDATE outbox_operation SET landing_until_ms = MAX(COALESCE(landing_until_ms, 0), ?)
            WHERE id = ? AND kind = 'batch' AND handed_off = 1
            """, arguments: [until, id])
    }

    /// A batch an earlier build left in flight (marked -1 by migration 0021) may have been submitted with no record of
    /// it: its window opens now, whether or not a task or a zone write later touches it.
    static func openLegacyWindows(nowMs: Int64, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE outbox_operation SET landing_until_ms = ? WHERE landing_until_ms = -1",
            arguments: [nowMs + Int64(landingWindow * 1000)])
    }

    /// No window is longer than `landingWindow`, so a later end was stored while the phone's clock was ahead. It is
    /// lowered, or a delete and everything behind it would wait until that date.
    static func capLandingWindows(nowMs: Int64, _ db: Database) throws {
        let latest = nowMs + Int64(landingWindow * 1000)
        try db.execute(
            sql: "UPDATE outbox_operation SET landing_until_ms = ? WHERE landing_until_ms > ?", arguments: [latest, latest])
    }

    /// Before emptied batches are removed: a refused one that had an earlier request with no reply is retired instead,
    /// so its `landing_until_ms` still holds a delete behind it.
    static func retireEmptiedLandings(_ db: Database) throws {
        try db.execute(sql: """
            UPDATE outbox_operation SET state = 'acknowledged', error_code = NULL
            WHERE kind = 'batch' AND state = 'quarantined' AND landing_until_ms IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM pending_upload WHERE pending_upload.batch_id = outbox_operation.id)
            """)
    }

    /// A background task the outbox cancelled after an in-process rescue confirmed its batch: its own request may
    /// still land (`openLandingWindow`).
    public func cancelledHandoff(_ id: Int64) async throws {
        let nowMs = clock().storeMilliseconds
        try await writer.write { db in try Self.openLandingWindow(id, nowMs: nowMs, db) }
    }

    private static func markHandedOff(_ id: Int64, _ db: Database) throws {
        try db.execute(sql: "UPDATE outbox_operation SET handed_off = 1 WHERE id = ?", arguments: [id])
    }

    /// The points of one batch operation, in commit order, each import point with its run's token, with the watch
    /// install each watch point came from on the point itself, so each goes out
    /// under its own `device_id` (DEC-059). A watch point stored before that has none and goes out under the phone
    /// install.
    public func batchUpload(_ id: Int64) async throws -> [Point] {
        try await writer.read { db in try Self.batchUpload(id, db) }
    }

    /// `batchRows` with the breaks and `keep` flags an area deleted since they were recorded asks for (`PurgedEdges`).
    private static func batchUpload(_ id: Int64, _ db: Database) throws -> [Point] {
        let points = try batchRows(id, db)
        guard !points.isEmpty, let edges = try PurgedEdges(Tombstone.fetchAll(db)) else { return points }
        return try edges.preparing(points, batch: id, db)
    }

    /// The points of one batch as stored.
    static func batchRows(_ id: Int64, _ db: Database) throws -> [Point] {
        try Row.fetchAll(db, sql: """
            SELECT \(PointRows.columns), import_run.token AS import_token
            FROM point JOIN pending_upload ON pending_upload.point_id = point.id
            LEFT JOIN import_run ON import_run.id = point.import_id
            WHERE pending_upload.batch_id = ? ORDER BY point.id
            """, arguments: [id]).map { row in
            var point = PointRows.point(row)
            point.importRun = row["import_token"]
            return point
        }
    }

    /// Operations not yet acknowledged (queued, in flight or quarantined), oldest first.
    public func operations() async throws -> [OutboxOperation] {
        try await writer.read { db in try Self.fetchOperations(db, includeAcknowledged: false) }
    }

    /// Forms one batch operation from up to `limit` pending rows not yet in a batch and appends it to
    /// the FIFO, in one transaction. Live points (phone, watch) go first, oldest first, then the rest,
    /// oldest first, so a large import never delays live tracking. Live points are looked for among the
    /// newest `liveScanWindow` unbatched rows only, so the write lock is never held for a scan of a
    /// whole import backlog; a live point older than that window goes out in its place among the rest.
    /// Rows an area delete holds back are skipped (`notHeld`). Nil when no such row exists.
    public func formBatch(limit: Int = Contract.maxOverlandFeatures) async throws -> OutboxOperation? {
        try await formBatch(limit: limit, liveScanWindow: Self.liveScanWindow)
    }

    static let liveScanWindow = 20_000

    /// A pending-upload row no area delete holds back: a held point is never batched while held, since it would go
    /// after the delete that judged it as already on the hub (`AreaDeleteHolds`, `markBreak`). A refused delete holds
    /// nothing.
    /// The same hold lookup is used when forming batches, retrying and marking in-flight points.
    /// A missing operation fails closed, including for a migrated legacy hold.
    static func heldByDelete(point: String, excludingStates: String) -> String {
        """
        EXISTS (SELECT 1 FROM area_delete_hold h LEFT JOIN outbox_operation d ON d.id = h.operation_id
            WHERE h.point_id = \(point) AND COALESCE(d.state, '') NOT IN (\(excludingStates)))
        """
    }

    static let notHeld = "NOT (\(heldByDelete(point: "pending_upload.point_id", excludingStates: "'quarantined'")))"

    func formBatch(limit: Int, liveScanWindow: Int) async throws -> OutboxOperation? {
        guard (1...Contract.maxOverlandFeatures).contains(limit) else { throw StoreError.invalidBatchLimit(limit) }
        let nowMs = clock().storeMilliseconds
        return try await writer.write { db in
            let ids = try ManagedInputRows.formCohort(limit: limit, liveScanWindow: liveScanWindow, db) ?? []
            guard !ids.isEmpty else { return nil }
            try db.execute(
                sql: "INSERT INTO outbox_operation (kind, state, created_ms) VALUES ('batch', 'queued', ?)", arguments: [nowMs])
            let batch = db.lastInsertedRowID
            for id in ids {
                try db.execute(sql: "UPDATE pending_upload SET batch_id = ? WHERE point_id = ?", arguments: [batch, id])
            }
            return OutboxOperation(id: batch, kind: .batch, state: .queued, pointCount: ids.count, localDeleted: nil)
        }
    }

    /// Claims a queued operation for sending. A batch in flight is no longer an unsent batch, but its points can reach
    /// the hub only once they are handed to a transport (`withCurrentBatch`). Only the head of the FIFO
    /// can be claimed: when an earlier operation became sendable after the caller read the queue (Send again put a
    /// batch back in its old place), this throws `operationNotAvailable` and the caller reads the queue again (#28).
    public func markInFlight(_ id: Int64) async throws {
        try await writer.write { db in
            try db.execute(sql: """
                UPDATE outbox_operation SET state = 'in_flight' WHERE id = ? AND state = 'queued'
                  AND NOT EXISTS (SELECT 1 FROM outbox_operation e WHERE e.state IN ('queued', 'in_flight')
                      AND (COALESCE(e.order_key, e.id) < COALESCE(outbox_operation.order_key, outbox_operation.id)
                           OR (COALESCE(e.order_key, e.id) = COALESCE(outbox_operation.order_key, outbox_operation.id)
                               AND e.id < outbox_operation.id)))
                """, arguments: [id])
            guard db.changesCount == 1 else { throw StoreError.operationNotAvailable(id) }
        }
    }

    /// The hub replied `{"result":"ok"}` to a batch in flight: its points leave pending state.
    public func acknowledgeBatch(_ id: Int64, watchPrivacyGaps: [WatchPrivacyGap] = []) async throws {
        let nowMs = clock().storeMilliseconds
        try await writer.write { db in
            try db.execute(
                sql: """
                    UPDATE outbox_operation SET state = 'acknowledged', acked_ms = ?
                    WHERE id = ? AND kind = 'batch' AND state = 'in_flight'
                    """,
                arguments: [nowMs, id])
            guard db.changesCount == 1 else { throw StoreError.operationNotAvailable(id) }
            let unsent = try WatchPrivacyGapRows.pending(for: Self.batchRows(id, db), db)
            for gap in watchPrivacyGaps {
                try db.execute(sql: "UPDATE watch_privacy_gap SET pending = 0 WHERE watch_install = ? AND after_ms = ?",
                               arguments: [gap.deviceID, gap.afterMilliseconds])
            }
            try db.execute(sql: "DELETE FROM pending_upload WHERE batch_id = ?", arguments: [id])
            for gap in unsent where !watchPrivacyGaps.contains(gap) {
                _ = try WatchPrivacyGapRows.queueCarrier(install: gap.deviceID, after: gap.afterMilliseconds, db)
            }
        }
    }

    static func fetchOperations(_ db: Database, includeAcknowledged: Bool) throws -> [OutboxOperation] {
        // Named one by one so that the index on the state serves it: nearly every row is acknowledged.
        let filter = includeAcknowledged ? "" : "WHERE o.state IN ('queued', 'in_flight', 'quarantined')"
        return try fetchOperations(db, where: filter, arguments: [])
    }

    static func fetchOperations(_ db: Database, where filter: String, arguments: StatementArguments) throws
        -> [OutboxOperation] {
        try Row.fetchAll(db, sql: """
            SELECT o.id, o.kind, o.state, o.delete_day, o.delete_lat, o.delete_lon, o.delete_radius_m, o.delete_import,
                   o.local_deleted,
                   o.hub_deleted, o.error_code,
                   (SELECT COUNT(*) FROM pending_upload p WHERE p.batch_id = o.id) AS point_count
            FROM outbox_operation o \(filter) ORDER BY COALESCE(o.order_key, o.id), o.id
            """, arguments: arguments).map { row in
            let kindText: String = row["kind"]
            let stateText: String = row["state"]
            var kind = OutboxOperationKind.batch
            if kindText == "delete" {
                if let run: Int64 = row["delete_import"] {
                    kind = .undoImport(run)
                } else if let dayText: String = row["delete_day"], let day = LocalDay(dayText) {
                    kind = .delete(.day(day))
                } else {
                    kind = .delete(.area(ZoneCircle(
                        centre: Coordinate(latitude: row["delete_lat"], longitude: row["delete_lon"]),
                        radiusMetres: row["delete_radius_m"])))
                }
            }
            return OutboxOperation(
                id: row["id"], kind: kind, state: OutboxOperationState(rawValue: stateText) ?? .queued,
                pointCount: row["point_count"], localDeleted: row["local_deleted"], hubDeleted: row["hub_deleted"],
                errorCode: row["error_code"])
        }
    }
}
