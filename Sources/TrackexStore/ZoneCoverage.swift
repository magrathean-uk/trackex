import Foundation
import GRDB
import TrackexCore

/// What a zone write does to what is stored, in the zone write's own transaction (round 2 review).
enum ZoneCoverage {
    /// No persisted state keeps a fix inside the current zones or `areas`: filter states and held watch batches.
    /// Runs at open, after each zone write and in each area delete.
    static func scrub(areas: [ZoneCircle] = [], _ db: Database) throws {
        try FilterStateRows.dropInterior(areas: areas, db)
        try HeldBatchRows.dropInterior(areas: areas, db)
    }

    /// A zone saved or moved over stored fixes: those not yet handed to the hub are never uploaded. Their pending
    /// uploads (unbatched, or in a queued or refused batch) are removed and the next uploaded fix of the same
    /// source carries a break, so the hub never joins a line across them. The fixes stay in local history, as the
    /// owner chose; a fix a transport holds now (`handed_off`, from its task's submission until it finishes without
    /// the hub confirming) or one acknowledged is not chased. A batch in flight that no transport holds still loses it
    /// (round 4 blocker 1).
    ///
    /// The fixes withdrawn are those inside `circles` (the zones just written); the walk that places breaks judges
    /// every fix under all active zones, and treats a fix withdrawn earlier as covered, so a second zone never makes
    /// a fix the first one withdrew a break carrier that would be queued again (round 3 blocker 1).
    ///
    /// `batch` limits the fixes looked at to one batch, whatever its state: a handoff rechecks only the batch it hands
    /// off, after clearing that batch's mark (`PhoneStore.withCurrentBatch`), through the `pending_upload_batch`
    /// index, so draining a large backlog never scans the whole of it once per batch. The search of every upload not
    /// yet handed off runs on zone writes only (round 4 medium 2), by position, so it reads what lies near `circles`.
    ///
    /// A handoff also withdraws a fix whose accuracy reaches into a zone (`ZoneSet.withholds`). A zone write judges the
    /// position only, so that its search stays near `circles`; the handoff of such a fix catches it.
    static func withdrawUploads(inside circles: [ZoneCircle], batch: Int64? = nil, _ db: Database) throws {
        let zones = ZoneSet(circles: circles)
        guard !zones.isEmpty else { return }
        let active = ZoneSet(circles: try GRDBZoneStore.circles(db) + circles)
        var covered: [Row] = []
        func collect(_ rows: RowCursor) throws {
            while let row = try rows.next() {
                let point = PointRows.point(row)
                if batch == nil ? zones.contains(point) : zones.withholds(point) { covered.append(row.copy()) }
            }
        }
        if let batch {
            try collect(Row.fetchCursor(db, sql: Self.batchCandidates, arguments: [batch]))
        } else {
            for circle in zones.circles {
                try collect(Row.fetchCursor(db, sql: Self.unsentCandidates, arguments: PhoneStore.boundingBox(of: circle)))
            }
        }
        guard !covered.isEmpty else { return }
        for id in Set(covered.map { $0["id"] as Int64 }) {
            try db.execute(sql: "DELETE FROM pending_upload WHERE point_id = ?", arguments: [id])
            try db.execute(sql: "UPDATE point SET upload_withdrawn = 1 WHERE id = ?", arguments: [id])
        }
        // One walk per source from its first withdrawn fix: after each run of fixes inside the zones (withdrawn, or
        // covered and already sent) the next fix outside carries the break; a covered fix already sent is never
        // queued again. A run with nothing after it leaves the break owed by the stream. A handoff stops once the fixes
        // it withdrew have their carriers: what lies later is not its to read.
        for source in Set(covered.map { $0["source"] as String }) {
            let times = covered.filter { $0["source"] as String == source }.map { $0["t_ms"] as Int64 }
            try markWithdrawnBreaks(
                source: source, start: times.min() ?? 0, until: batch == nil ? nil : times.max(), active: active,
                byAccuracy: batch != nil, db)
        }
        // A queued or refused batch left with nothing to send is removed.
        try PhoneStore.retireEmptiedLandings(db)
        try db.execute(sql: """
            DELETE FROM outbox_operation WHERE kind = 'batch' AND state IN ('queued', 'quarantined')
              AND NOT EXISTS (SELECT 1 FROM pending_upload WHERE batch_id = outbox_operation.id)
              AND NOT EXISTS (SELECT 1 FROM area_delete_hold WHERE operation_id = outbox_operation.id)
              AND NOT EXISTS (SELECT 1 FROM outbox_operation r WHERE r.root_id = outbox_operation.id)
            """)
    }

    /// Resolve tied rows as one group: both orders are possible in the hub's source sequence. Only a point an ordinary
    /// upload can take carries a break (`PhoneStore.canCarryBreak`); until one that no zone withholds does, the break
    /// stays owed. A point still waiting that only its accuracy withholds takes an owed break as well, for the zone may
    /// be gone at its handoff. A restore walks the whole history of a source; `until` ends the walk after that time once
    /// nothing is owed. `byAccuracy` also treats a fix whose accuracy reaches a zone as covered.
    static func markWithdrawnBreaks(
        source: String, start: Int64, until: Int64? = nil, active: ZoneSet, byAccuracy: Bool, _ db: Database
    ) throws {
        var owed = false
        var owedInstalls: Set<String> = []
        var breaks: [Int64] = []
        func finish(_ group: CoverageGroup) throws {
            owedInstalls.formUnion(group.installs)
            var carriers: [Int64] = []
            if owed || group.covered { carriers = try group.clear.filter { try PhoneStore.canCarryBreak($0, db) } }
            if owed { breaks.append(contentsOf: group.waiting) }
            breaks.append(contentsOf: carriers)
            if group.covered {
                owed = true
            } else if !carriers.isEmpty {
                owed = false
                owedInstalls.removeAll()
            }
        }
        do {
            let walk = try Row.fetchCursor(db, sql: """
                SELECT \(PointRows.columns), point.upload_withdrawn, \(PhoneStore.pendingColumn) FROM point
                WHERE source = ? AND t_ms >= ? ORDER BY t_ms
                """, arguments: [source, start])
            var time: Int64?
            var group = CoverageGroup()
            while let row = try walk.next() {
                let rowTime: Int64 = row["t_ms"]
                if let time, time != rowTime {
                    try finish(group)
                    group = CoverageGroup()
                    if let until, rowTime > until, !owed { break }
                }
                group.add(row, active: active, byAccuracy: byAccuracy)
                time = rowTime
            }
            try finish(group)
        }
        for id in breaks { try PhoneStore.setBreak(id, db) }
        guard owed else { return }
        if source == PointSource.watch.rawValue {
            for install in owedInstalls { try FilterStateRows.oweBreak("watch:\(install)", db) }
        } else if let stream = Self.stream(source: source, watchInstall: nil) {
            try FilterStateRows.oweBreak(stream, db)
        }
    }

    private struct CoverageGroup {
        var covered = false
        /// The fixes no zone withholds.
        var clear: [Int64] = []
        /// The fixes still waiting that only their accuracy withholds.
        var waiting: [Int64] = []
        var installs: Set<String> = []

        mutating func add(_ row: Row, active: ZoneSet, byAccuracy: Bool) {
            let point = PointRows.point(row)
            let withdrawn: Bool = row["upload_withdrawn"]
            let inside = active.contains(point)
            let withheld = active.withholds(point)
            if !withdrawn && !inside && withheld && row["pending"] as Bool { waiting.append(row["id"]) }
            if withdrawn || (byAccuracy ? withheld : inside) {
                covered = true
                if let install: String = row["watch_install"] { installs.insert(install) }
            } else if !withheld {
                clear.append(row["id"])
            }
        }
    }

    /// The fixes of one batch, for the recheck at its handoff.
    static let batchCandidates = """
        SELECT \(PointRows.columns) FROM pending_upload u
        JOIN point ON point.id = u.point_id
        WHERE u.batch_id = ?
        """

    /// The fixes in a bounding box not yet handed to the hub. CROSS JOIN keeps `point` outermost, so SQLite searches
    /// `point_lat_lon` instead of reading every pending row.
    private static let unsentCandidates = """
        SELECT \(PointRows.columns) FROM point
        CROSS JOIN pending_upload u ON u.point_id = point.id
        LEFT JOIN outbox_operation o ON o.id = u.batch_id
        WHERE point.lat BETWEEN ? AND ? AND (? OR point.lon BETWEEN ? AND ?)
          AND (u.batch_id IS NULL OR o.state IN ('queued', 'quarantined') OR (o.state = 'in_flight' AND o.handed_off = 0))
        """

    /// The live stream a source's next fix arrives on, for a break owed past its last stored fix.
    static func stream(source: String, watchInstall: String?) -> String? {
        switch source {
        case PointSource.phone.rawValue: GRDBPointSink.streamKey(.phone)
        case PointSource.watch.rawValue: watchInstall.map { "watch:\($0)" }
        default: nil
        }
    }
}
