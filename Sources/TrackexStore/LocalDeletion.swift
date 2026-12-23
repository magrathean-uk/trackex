import Foundation
import GRDB
import TrackexCore

/// Local deletion by day or area (interface 8).
extension PhoneStore {
    /// In one transaction: removes every stored point that matches the target (its local day, or
    /// inside the circle) with its marker and pending-upload row, drops batches not yet sent (or quarantined) that are
    /// left empty, appends the hub `delete` operation to the FIFO behind every earlier operation
    /// (a batch in flight finishes first) and records the permanent tombstone with `deleted_at` now.
    /// The ticket's id is the delete operation's id. An area delete first sets breaks on points held in
    /// batches and marks the ones to hold back from Send again (`AreaDeleteHolds`).
    public func deleteLocally(
        _ target: DeletionTarget, recovery: HubRecoveryMutation? = nil, holdForRecovery: Bool = false
    ) async throws -> DeletionTicket {
        if case .area(let circle) = target { try validateRadius(circle.radiusMetres) }
        let nowMs = clock().storeMilliseconds
        let store = self
        return try await writer.write { db in
            try Self.deleteLocally(target, nowMs: nowMs, store: store,
                                   admission: (recovery, holdForRecovery), db)
        }
    }

    /// Every tombstone, oldest first, as targets with their `deleted_at`.
    public func tombstones() async throws -> [(target: DeletionTarget, deletedAt: Date)] {
        try await writer.read { db in
            try Tombstone.fetchAll(db).map { ($0.target, Date(storeMilliseconds: $0.deletedMs)) }
        }
    }

    // swiftlint:disable:next function_body_length
    private static func deleteLocally(
        _ target: DeletionTarget, nowMs: Int64, store: PhoneStore,
        admission: (HubRecoveryMutation?, Bool), _ db: Database
    ) throws -> DeletionTicket {
        // Capture attempted uploads before point deletion cascades through pending rows and batches.
        let ownOperations: [String]
        if let position = admission.0?.position {
            ownOperations = try String.fetchAll(db, sql: """
                SELECT DISTINCT a.operation_id FROM managed_input_attempt a
                WHERE a.recovery_identity = ? AND a.generation = ?
                ORDER BY a.operation_id
                """, arguments: [position.identity, Int64(position.generation)])
        } else {
            ownOperations = []
        }
        let removed: Int, latestMs: Int64?
        let day: String?, circle: ZoneCircle?
        var heldBack: [Int64: Bool] = [:]
        switch target {
        case .day(let localDay):
            day = localDay.description
            circle = nil
            latestMs = try Int64.fetchOne(db, sql: "SELECT MAX(t_ms) FROM point WHERE day = ?", arguments: [day])
            try db.execute(sql: "DELETE FROM point WHERE day = ?", arguments: [day])
            removed = db.changesCount
            // The day's positions a Watch transfer left outside `point` go too.
            let deleted = Tombstone(target: target, deletedMs: nowMs)
            try FilterStateRows.dropCovered(by: [deleted], db)
            try HeldBatchRows.dropCovered(by: [deleted], db)
            // A day already deleted here and still waiting for the hub gets no second hub delete and tombstone
            // (R1-ALERTS round 3): the earlier ticket stands and its tombstone covers the day up to now. An
            // acknowledged one is sent again, since the hub may hold the day once more (another phone's upload, a
            // restored copy). A quarantined one may be deleted again.
            if removed == 0, !admission.1,
               let earlier = try earlierDayDelete(localDay, recovery: admission.0?.position, db) {
                try extendTombstone(of: earlier, to: nowMs, db)
                return DeletionTicket(id: DeletionID(rawValue: earlier), target: target, localDeleted: 0)
            }
        case .area(let area):
            day = nil
            circle = area
            let gone = try removePoints(inside: area, db)
            removed = gone.count
            latestMs = gone.latestMs
            heldBack = gone.heldBack
        }
        try store.step(.matchingPointsDeleted)

        try retireEmptiedLandings(db)
        try db.execute(sql: """
            DELETE FROM outbox_operation
            WHERE kind = 'batch' AND state IN ('queued', 'quarantined')
              AND NOT EXISTS (SELECT 1 FROM pending_upload WHERE pending_upload.batch_id = outbox_operation.id)
            """)
        try store.step(.unsentBatchesPruned)

        try db.execute(
            sql: """
                INSERT INTO outbox_operation (kind, state, created_ms, delete_day, delete_lat, delete_lon,
                                              delete_radius_m, local_deleted, resend_before_ms)
                VALUES ('delete', 'queued', ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [nowMs, day, circle?.centre.latitude, circle?.centre.longitude, circle?.radiusMetres, removed,
                        try hubCutoff(target, nowMs: nowMs, latestRemovedMs: latestMs, db)])
        let operation = db.lastInsertedRowID
        try saveRecoveryDelete(operation, recovery: admission.0, hold: admission.1, db)
        if admission.0 != nil {
            try db.execute(sql: "UPDATE recovery_delete SET own_sealed = 0 WHERE operation_id = ?", arguments: [operation])
        }
        for inputID in ownOperations {
            try db.execute(sql: "INSERT INTO recovery_delete_own (operation_id, input_id) VALUES (?, ?)",
                           arguments: [operation, inputID])
        }
        for (id, removedGap) in heldBack {
            try db.execute(sql: "INSERT INTO area_delete_hold (point_id, operation_id, removed_gap) VALUES (?, ?, ?)",
                           arguments: [id, operation, removedGap])
        }
        try store.step(.deleteOperationQueued)

        try db.execute(
            sql: """
                INSERT INTO tombstone (kind, day, lat, lon, radius_m, deleted_ms, operation_id)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                day == nil ? "area" : "day", day, circle?.centre.latitude, circle?.centre.longitude,
                circle?.radiusMetres, nowMs, operation
            ])
        try store.step(.tombstoneWritten)
        return DeletionTicket(id: DeletionID(rawValue: operation), target: target, localDeleted: removed)
    }

    /// The hub's `before_ms` for a new delete: up to now, or past the last point removed here should another device's
    /// clock have dated it later. The queue is part of the phone's backup, so a delete can be sent again long after it
    /// ran; with the cutoff it leaves what was recorded since. It never ends before that of an earlier delete of the
    /// target the hub refused, whose points are gone here and still on the hub (`settleRefusedDeletes`). Nil for a day
    /// that has not begun anywhere: whatever the hub holds there is dated wrongly, and a cutoff would keep it.
    private static func hubCutoff(
        _ target: DeletionTarget, nowMs: Int64, latestRemovedMs: Int64?, _ db: Database
    ) throws -> Int64? {
        if case .day(let day) = target, day > PurgedArea.latestDay(of: Date(storeMilliseconds: nowMs)) { return nil }
        var key: [(any DatabaseValueConvertible)?] = [nil, nil, nil, nil]
        switch target {
        case .day(let day): key[0] = day.description
        case .area(let circle): key[1...3] = [circle.centre.latitude, circle.centre.longitude, circle.radiusMetres]
        }
        let refusedMs = try Int64.fetchOne(db, sql: """
            SELECT MAX(resend_before_ms) FROM outbox_operation WHERE state = 'quarantined' AND kind = 'delete'
              AND delete_day IS ? AND delete_lat IS ? AND delete_lon IS ? AND delete_radius_m IS ?
            """, arguments: StatementArguments(key))
        return max(nowMs, latestRemovedMs.map { $0 + 1 } ?? nowMs, refusedMs ?? nowMs)
    }

    static func saveRecoveryDelete(
        _ operation: Int64, recovery: HubRecoveryMutation?, hold: Bool, _ db: Database
    ) throws {
        if let recovery {
            guard let generation = Int64(exactly: recovery.position.generation),
                  let revision = Int64(exactly: recovery.position.revision) else {
                throw StoreError.operationNotAvailable(operation)
            }
            try db.execute(sql: """
                INSERT INTO recovery_delete (operation_id, receipt_id, recovery_id, generation, revision)
                VALUES (?, ?, ?, ?, ?)
                """, arguments: [operation, recovery.operationID, recovery.position.identity, generation, revision])
        } else if hold {
            try db.execute(sql: """
                UPDATE outbox_operation SET state = 'quarantined', error_code = 'history_unavailable' WHERE id = ?
                """, arguments: [operation])
        }
    }

    /// Moves the cutoff of a repeated day delete forward, here and in the request still waiting, so points recorded
    /// since the first one are dropped when they arrive from the Watch and removed on the hub.
    private static func extendTombstone(of operation: Int64, to nowMs: Int64, _ db: Database) throws {
        try db.execute(sql: "UPDATE tombstone SET deleted_ms = ? WHERE operation_id = ? AND deleted_ms < ?",
                       arguments: [nowMs, operation, nowMs])
        // The trigger on `tombstone` sees inserts only.
        if db.changesCount > 0 { try db.execute(sql: "UPDATE rules_revision SET value = value + 1") }
        try db.execute(sql: "UPDATE outbox_operation SET resend_before_ms = ? WHERE id = ? AND resend_before_ms < ?",
                       arguments: [nowMs, operation, nowMs])
    }

    /// The newest delete of `day` still waiting for the hub, if any. One sent again after a restore is not reused:
    /// it carries the first deletion's cutoff, from before it was queued, so the hub would keep what was recorded since.
    private static func earlierDayDelete(_ day: LocalDay, recovery: HubRecoveryPosition?, _ db: Database) throws -> Int64? {
        if let recovery {
            guard let generation = Int64(exactly: recovery.generation),
                  let revision = Int64(exactly: recovery.revision) else { return nil }
            // Repeated taps while this exact operation is pending reuse it. Once acknowledged, fresh
            // authorisation can cover records that were accepted after the original operation.
            return try Int64.fetchOne(db, sql: """
                SELECT o.id FROM outbox_operation o JOIN recovery_delete r ON r.operation_id = o.id
                WHERE o.kind = 'delete' AND o.delete_day = ? AND o.state IN ('queued', 'in_flight')
                  AND r.recovery_id = ? AND r.generation = ? AND r.revision = ?
                ORDER BY o.id DESC LIMIT 1
                """, arguments: [day.description, recovery.identity, generation, revision])
        }
        return try Int64.fetchOne(db, sql: """
            SELECT id FROM outbox_operation
            WHERE kind = 'delete' AND delete_day = ? AND state IN ('queued', 'in_flight')
              AND (resend_before_ms IS NULL OR resend_before_ms >= created_ms)
            ORDER BY id DESC LIMIT 1
            """, arguments: [day.description])
    }

    private struct RemovedPoints {
        let count: Int
        /// The latest time among them.
        let latestMs: Int64?
        /// The held points to hold back from Send again.
        let heldBack: [Int64: Bool]
    }

    /// Removes the area's points after setting the breaks `AreaDeleteHolds` finds for points held in batches.
    private static func removePoints(inside circle: ZoneCircle, _ db: Database) throws -> RemovedPoints {
        let points = try storedPoints(inside: circle, db)
        let ids = points.map(\.id)
        var plan = AreaDeleteHolds(circle: circle, removed: Set(ids))
        try plan.run(db)
        try ZoneCoverage.scrub(areas: [circle], db)
        // Through `markBreak` also for a point in flight: once handed off its body may have gone out without the flag, and only an
        // acknowledged upload that carries it may count as the hub having it (#84), whatever this delete's fate.
        for id in plan.breaks + plan.gapBreaks {
            try markBreak(id, db)
        }
        // Many points per statement, since recording waits for this transaction.
        for start in stride(from: 0, to: ids.count, by: 256) {
            let chunk = ids[start..<min(start + 256, ids.count)]
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            try db.execute(sql: "DELETE FROM point WHERE id IN (\(placeholders))", arguments: StatementArguments(chunk))
        }
        return RemovedPoints(
            count: ids.count, latestMs: points.map(\.tMs).max(),
            heldBack: Dictionary(uniqueKeysWithValues: plan.held.map { ($0, plan.removedGapHolds.contains($0)) }))
    }

    /// Finds safe carriers for a withdrawn fix on either side of an ambiguous time tie.
    private static func breakCarriers(source: String, time: Int64, excluding id: Int64, zones: ZoneSet, _ db: Database) throws -> [Int64] {
        let later = try Row.fetchCursor(db, sql: """
            SELECT id, t_ms, lat, lon FROM point WHERE source = ? AND t_ms >= ? AND id != ?
              AND upload_withdrawn = 0 ORDER BY t_ms
            """, arguments: [source, time, id])
        var ids: [Int64] = []
        var carrierTime: Int64?
        while let next = try later.next() {
            let nextTime: Int64 = next["t_ms"]
            if let carrierTime, nextTime > carrierTime, carrierTime > time { break }
            guard !zones.contains(Coordinate(latitude: next["lat"], longitude: next["lon"])) else { continue }
            ids.append(next["id"])
            carrierTime = nextTime
        }
        return ids
    }

    /// A Watch repair must not queue a covered or withdrawn carrier, even if it was already acknowledged.
    static func markEligibleBreak(_ id: Int64, zones: ZoneSet, _ db: Database) throws {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT source, t_ms, lat, lon, upload_withdrawn FROM point WHERE id = ?
            """, arguments: [id]) else { return }
        let source: String = row["source"]
        let covered = zones.contains(Coordinate(latitude: row["lat"], longitude: row["lon"]))
        guard source == PointSource.watch.rawValue, covered, !(row["upload_withdrawn"] as Bool) else {
            try markBreak(id, db)
            return
        }
        let carriers = try breakCarriers(source: source, time: row["t_ms"], excluding: id, zones: zones, db)
        for carrier in carriers { try markBreak(carrier, db) }
    }

    /// Sets `break_before` on stored point `id` so that the hub gets it too (its ingest sets the flag on a key it
    /// already holds, hub-v1 interface 2). A point not yet sent (no batch, or a queued or quarantined one) carries
    /// it in its upload. A point in flight may have gone out without it (once handed off) and one already acknowledged is on the
    /// hub without it, so either is queued to be sent again. Nothing changes for a point that already has the
    /// flag. Every change goes through here, so a point with the flag and no pending-upload row has had it
    /// acknowledged by the hub in an upload that carried it (#84).
    ///
    /// A point in flight that an area delete holds back (by a delete not refused) was judged as reaching
    /// the hub before that delete, so it is never left for `formBatch` (which skips held rows): it goes again in a
    /// batch of its own in the in-flight batch's place in the FIFO, ahead of the delete. Should that batch be
    /// refused, the hold keeps it out of Send again once the hub may have run the delete.
    ///
    /// A fix whose upload a zone write withdrew (`upload_withdrawn`) never reaches the hub, so it is never queued
    /// again: the break goes to the next fix of its source instead (round 3 blocker 1).
    static func markBreak(_ id: Int64, _ db: Database) throws {
        if let withdrawn = try Row.fetchOne(
            db, sql: "SELECT source, t_ms, watch_install FROM point WHERE id = ? AND upload_withdrawn = 1", arguments: [id]) {
            // The next fix that can carry it: not withdrawn and outside every zone, since a covered fix already sent is
            // never queued again either. With none stored yet, the live stream owes the break.
            let zones = ZoneSet(circles: try GRDBZoneStore.circles(db))
            let time: Int64 = withdrawn["t_ms"]
            let carriers = try breakCarriers(source: withdrawn["source"], time: time, excluding: id, zones: zones, db)
            for carrier in carriers { try markBreak(carrier, db) }
            if !carriers.isEmpty { return }
            if let stream = ZoneCoverage.stream(source: withdrawn["source"], watchInstall: withdrawn["watch_install"]) {
                try FilterStateRows.oweBreak(stream, db)
            }
            return
        }
        guard let row = try Row.fetchOne(db, sql: """
            SELECT p.break_before, u.point_id IS NOT NULL AS pending, o.state, o.created_ms,
                   COALESCE(o.order_key, o.id) AS place,
                   \(heldByDelete(point: "p.id", excludingStates: "'quarantined'")) AS held
            FROM point p
            LEFT JOIN pending_upload u ON u.point_id = p.id LEFT JOIN outbox_operation o ON o.id = u.batch_id
            WHERE p.id = ?
            """, arguments: [id]), !(row["break_before"] as Bool)
        else { return }
        try db.execute(sql: "UPDATE point SET break_before = 1 WHERE id = ?", arguments: [id])
        if !(row["pending"] as Bool) {
            try db.execute(sql: "INSERT INTO pending_upload (point_id, batch_id) VALUES (?, NULL)", arguments: [id])
        } else if (row["state"] as String?) == OutboxOperationState.inFlight.rawValue {
            var batch: Int64?
            if row["held"] as Bool {
                try db.execute(
                    sql: "INSERT INTO outbox_operation (kind, state, created_ms, order_key) VALUES ('batch', 'queued', ?, ?)",
                    arguments: [row["created_ms"] as Int64, row["place"] as Int64])
                batch = db.lastInsertedRowID
            }
            try db.execute(sql: "UPDATE pending_upload SET batch_id = ? WHERE point_id = ?", arguments: [batch, id])
        }
    }

    /// Whether the edge passes strictly inside the circle (an end inside counts), in the plane around its centre
    /// that `ZoneSet` uses, the edge taken the short way round (`ZoneGeometry`).
    static func entersCircle(from a: Coordinate, to b: Coordinate, circle: ZoneCircle) -> Bool {
        let (p, q) = ZoneGeometry.edge(from: a, to: b, around: circle.centre)
        let dx = q.x - p.x
        let dy = q.y - p.y
        let length2 = dx * dx + dy * dy
        let t = length2 > 0 ? min(max(-(p.x * dx + p.y * dy) / length2, 0), 1) : 0
        return hypot(p.x + t * dx, p.y + t * dy) < circle.radiusMetres
    }

    /// The circle's bounding box, as the arguments of `lat BETWEEN ? AND ? AND (? OR lon BETWEEN ? AND ?)`.
    static func boundingBox(of circle: ZoneCircle) -> StatementArguments {
        let latSpan = circle.radiusMetres / Contract.earthRadiusMetres * 180 / .pi * 1.01
        let cosLat = cos(circle.centre.latitude * .pi / 180)
        let lonSpan = cosLat > 0 ? latSpan / cosLat : 360
        let west = circle.centre.longitude - lonSpan
        let east = circle.centre.longitude + lonSpan
        // A box that reaches over the antimeridian continues on its far side (`ZoneGeometry`): keep the latitude band.
        let wraps = west < -180 || east > 180
        return [circle.centre.latitude - latSpan, circle.centre.latitude + latSpan, wraps, west, east]
    }

    /// The points inside the circle (negative gap, as `ZoneSet`), with a bounding-box prefilter.
    private static func storedPoints(inside circle: ZoneCircle, _ db: Database) throws -> [(id: Int64, tMs: Int64)] {
        let set = ZoneSet(circles: [circle])
        let rows = try Row.fetchAll(
            db, sql: "SELECT id, t_ms, lat, lon FROM point WHERE lat BETWEEN ? AND ? AND (? OR lon BETWEEN ? AND ?)",
            arguments: boundingBox(of: circle))
        return rows.compactMap { row -> (id: Int64, tMs: Int64)? in
            guard set.contains(Coordinate(latitude: row["lat"], longitude: row["lon"])) else { return nil }
            return (id: row["id"], tMs: row["t_ms"])
        }
    }
}

/// The uploads a managed delete has still to check before its own-operation list is sealed.
extension PhoneStore {
    /// The unchecked uploads in the order that settles most of them soonest: those the hub confirmed, last in the FIFO
    /// first, then those whose outcome is not known here (`acked_ms` is set on a managed batch only by the hub's proof).
    public func recoveryDeleteUncheckedInputs(_ id: Int64) async throws -> [String] {
        try await writer.read { db in
            try String.fetchAll(db, sql: """
                SELECT c.input_id FROM recovery_delete_own c
                LEFT JOIN managed_input_attempt a ON a.operation_id = c.input_id
                LEFT JOIN outbox_operation o ON o.id = a.batch_id
                WHERE c.operation_id = ?
                ORDER BY o.acked_ms IS NULL, COALESCE(o.order_key, o.id) DESC, o.id DESC, c.input_id
                """, arguments: [id])
        }
    }

    /// The hub's receipt puts upload `inputID` at or before the delete's authorised revision, so the delete need not
    /// list it. Drops it, and every confirmed upload that must have landed before it, from the unchecked ones; returns
    /// what was dropped. Kept in the store, so a retry does not ask for these receipts again.
    ///
    /// A confirmed batch landed before `inputID`'s batch when it is older (its id) and not behind it in the FIFO: only
    /// the head of the FIFO is claimed (`markInFlight`) and a quarantined batch is never sent under its own id again, so
    /// it was confirmed before the later one was claimed. Both are needed: "Send again" puts a new batch in an old place.
    /// An upload not confirmed here may have landed at any time and is always checked by its own receipt.
    public func settleRecoveryDeleteInputs(_ id: Int64, through inputID: String) async throws -> Set<String> {
        try await writer.write { db in
            let sealed = try Int.fetchOne(db, sql: "SELECT own_sealed FROM recovery_delete WHERE operation_id = ?",
                                          arguments: [id])
            guard sealed == 0 else { throw StoreError.operationNotAvailable(id) }
            let earlier = try String.fetchAll(db, sql: """
                SELECT c.input_id FROM recovery_delete_own c
                JOIN managed_input_attempt a ON a.operation_id = c.input_id
                JOIN outbox_operation o ON o.id = a.batch_id
                JOIN managed_input_attempt proved ON proved.operation_id = ?
                JOIN outbox_operation p ON p.id = proved.batch_id
                WHERE c.operation_id = ? AND o.acked_ms IS NOT NULL AND p.acked_ms IS NOT NULL
                  AND o.id < p.id AND COALESCE(o.order_key, o.id) <= COALESCE(p.order_key, p.id)
                """, arguments: [inputID, id])
            let settled = Set(earlier + [inputID])
            for input in settled {
                try db.execute(sql: "DELETE FROM recovery_delete_own WHERE operation_id = ? AND input_id = ?",
                               arguments: [id, input])
            }
            return settled
        }
    }
}
