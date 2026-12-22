import Foundation
import GRDB
import TrackexCore

extension GRDBPointSink {
    /// The points no tombstone covers and whose key no import undo removed, and the last point of each run of
    /// points of one source that an area tombstone dropped (`breakAfter`). Reads only.
    static func tombstoneFiltered(
        _ points: [Point], tombstones: [Tombstone], _ db: Database
    ) throws -> (kept: [Point], areaGaps: [Point]) {
        let undone = try db.cachedStatement(sql: "SELECT EXISTS (SELECT 1 FROM undone_key WHERE t_ms = ? AND source = ?)")
        var kept: [Point] = []
        var open: [PointSource: Point] = [:]
        var gaps: [Point] = []
        // Each area's geometry is built once here, not once per point and tombstone.
        let coverage = tombstones.map(\.coverage)
        for p in points {
            let covering = coverage.filter { $0.covers(p) }
            if !covering.isEmpty {
                if covering.contains(where: \.isArea) { open[p.source] = p }
                continue
            }
            let key = StoredPointKey(p)
            if try Bool.fetchOne(undone, arguments: [key.milliseconds, key.source.rawValue]) ?? false { continue }
            if let gap = open.removeValue(forKey: p.source) { gaps.append(gap) }
            kept.append(p)
        }
        return (kept, gaps + open.values)
    }

    /// Finish a covered Watch tail now, so an unfinished delivery retains only
    /// the gap and the timestamp. Leave ordinary day filtering in stream order.
    static func includingPurgedTail(
        _ points: [Point], watch: Bool, state: inout ZoneFilterState, tombstones: [Tombstone]
    ) -> [Point] {
        guard watch, let held = state.held, tombstones.contains(where: { $0.isArea && $0.covers(held) }) else {
            return points
        }
        state.held = nil
        return points + [held]
    }

    /// Retain the timestamp watermark separately from an erased raw coordinate.
    static func guardAfterPurge(
        _ points: [Point], install: String, tombstones: [Tombstone], state: inout ZoneFilterState, _ db: Database
    ) throws {
        // An unfinished stream releases its held point on the next edge.
        // Its raw reference must survive until then or the point is lost.
        if state.held == nil, let raw = state.previousRaw, tombstones.contains(where: { $0.covers(raw) }) {
            state.previousRaw = nil
        }
        if !points.isEmpty, let edges = PurgedWatchEdges(tombstones) {
            try edges.repairSuccessors(points, install: install, db)
        }
    }

    static func applyAreaGaps(
        _ gaps: [Point], watchInstall: String?, state: inout ZoneFilterState, receipt: inout PointSinkReceipt, _ db: Database
    ) throws {
        for gap in gaps {
            if gap.source == .watch, let watchInstall {
                if try WatchPrivacyGapRows.record(install: watchInstall, after: gap.timestamp.storeMilliseconds, db) {
                    receipt.queuedGapCarrier = true
                }
            } else {
                try breakAfter(gap, state: &state, db)
            }
        }
    }

    /// A point an area tombstone dropped lay between its neighbours, and the hub never saw it, so the next point
    /// of its source must start a new segment or the hub joins the two across the deleted area (#19): the
    /// stream's held point when that comes first (it is stored by a later commit), otherwise the next stored
    /// one, this commit's or an earlier one; one already sent goes again with the flag (`PhoneStore.markBreak`).
    static func breakAfter(_ gap: Point, state: inout ZoneFilterState, _ db: Database) throws {
        let after = gap.timestamp.storeMilliseconds
        // With nothing of the source before it, there is no line to break.
        guard try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM point WHERE source = ? AND (t_ms < ? OR (source = 'watch' AND t_ms = ?)))",
            arguments: [gap.source.rawValue, after, after]) ?? false
        else { return }
        let next = try Row.fetchAll(db, sql: """
            SELECT id, t_ms FROM point WHERE source = ? AND t_ms IN (
                SELECT MIN(t_ms) FROM point WHERE source = ? AND (t_ms > ? OR (source = 'watch' AND t_ms = ?))
                UNION SELECT MIN(t_ms) FROM point WHERE source = ? AND t_ms > ?)
            ORDER BY t_ms
            """, arguments: [gap.source.rawValue, gap.source.rawValue, after, after, gap.source.rawValue, after])
        if var held = state.held, held.source == gap.source {
            let heldMs = held.timestamp.storeMilliseconds
            let watch = gap.source == .watch
            let later = next.first { ($0["t_ms"] as Int64) > after }
            let precedesLater = later.map {
                let nextMs: Int64 = $0["t_ms"]
                return heldMs < nextMs || (watch && heldMs == nextMs)
            } ?? true
            if heldMs > after || (watch && heldMs == after), precedesLater {
                held.breakBefore = true
                state.held = held
                if heldMs > after && next.allSatisfy({ ($0["t_ms"] as Int64) > heldMs }) { return }
            }
        }
        if gap.source == .watch {
            let zones = ZoneSet(circles: try GRDBZoneStore.circles(db))
            for row in next { try PhoneStore.markEligibleBreak(row["id"], zones: zones, db) }
        } else {
            for row in next { try PhoneStore.markBreak(row["id"], db) }
        }
    }
}
