import Foundation
import GRDB
import TrackexCore

/// What is left of a delivery once deleted fixes are taken out.
struct LiveFixes {
    var kept: [Point]
    /// The last fix of each run of one source that an area delete removed.
    var areaGaps: [Point]
    /// A removed fix carried a break and no fix left after it could take it.
    var breakAfter: Bool
}

/// An import run whose undo has still to remove its keys from `next` on.
private struct UnfinishedUndo {
    let id: Int64
    let source: String
    let next: Int64
}

extension GRDBPointSink {
    /// The points no tombstone covers and whose key no import undo removed or has still to remove. A break a removed
    /// point carried passes to the next one kept, as it does from a held batch (`HeldBatch.without`). The last point
    /// of each run of points of one source that an area tombstone dropped is in `areaGaps`. Reads only.
    static func tombstoneFiltered(_ points: [Point], tombstones: [Tombstone], _ db: Database) throws -> LiveFixes {
        let undone = try db.cachedStatement(sql: "SELECT EXISTS (SELECT 1 FROM undone_key WHERE t_ms = ? AND source = ?)")
        let awaiting = try KeysAwaitingUndo(db)
        var kept: [Point] = []
        var open: [PointSource: Point] = [:]
        var gaps: [Point] = []
        var owed = false
        // Each area's geometry is built once here, not once per point and tombstone.
        let coverage = tombstones.map(\.coverage)
        for var p in points {
            let covering = coverage.filter { $0.covers(p) }
            if !covering.isEmpty {
                if covering.contains(where: \.isArea) { open[p.source] = p }
                owed = owed || p.breakBefore
                continue
            }
            let key = StoredPointKey(p)
            if try Bool.fetchOne(undone, arguments: [key.milliseconds, key.source.rawValue]) ?? false
                || awaiting.contains(key) {
                owed = owed || p.breakBefore
                continue
            }
            if let gap = open.removeValue(forKey: p.source) { gaps.append(gap) }
            if owed { p.breakBefore = true }
            owed = false
            kept.append(p)
        }
        return LiveFixes(kept: kept, areaGaps: gaps + open.values, breakAfter: owed)
    }

    /// `points` without the fixes a delete removed and its tombstone cannot cover (`deleted_fix`), before anything
    /// filters, holds or counts them. A break one carried passes to the next fix, or is `breakAfter` at the end; an
    /// area's leave the same gaps as `tombstoneFiltered`. Reads only.
    static func withoutDeletedFixes(_ points: [Point], _ db: Database) throws -> LiveFixes {
        let query = try db.cachedStatement(sql: "SELECT area FROM deleted_fix WHERE t_ms = ? AND source = ? AND day = ?")
        var kept: [Point] = []
        var open: [PointSource: Point] = [:]
        var gaps: [Point] = []
        var owed = false
        for var p in points {
            if let day = p.calendarDay,
               let area = try Bool.fetchOne(query, arguments: [p.timestamp.storeMilliseconds, p.source.rawValue, day.description]) {
                if area { open[p.source] = p }
                owed = owed || p.breakBefore
                continue
            }
            if let gap = open.removeValue(forKey: p.source) { gaps.append(gap) }
            if owed { p.breakBefore = true }
            owed = false
            kept.append(p)
        }
        return LiveFixes(kept: kept, areaGaps: gaps + open.values, breakAfter: owed)
    }

    /// Gives a removed fix's trailing break to the point the stream still holds, which follows every one filtered
    /// here; returns whether the break is still owed. A late batch leaves the newer stream's held point alone.
    static func owedPastHeld(_ owed: Bool, late: Bool, state: inout ZoneFilterState) -> Bool {
        guard owed, !late, state.held != nil else { return owed }
        state.held?.breakBefore = true
        return false
    }

    /// A repeated copy without its deleted fixes, so a break one of them carries reaches the next fix of the copy.
    /// With none left to take it, `breakAfter` is set (`takeTrailingBreak`). The area gaps are left out: the delete
    /// and the first delivery have dealt with them.
    static func passingDeletedBreaks(_ points: [Point], _ db: Database) throws -> LiveFixes {
        guard points.contains(where: \.breakBefore) else { return LiveFixes(kept: points, areaGaps: [], breakAfter: false) }
        let live = try withoutDeletedFixes(points, db)
        let filtered = try tombstoneFiltered(live.kept, tombstones: Tombstone.fetchAll(db), db)
        return LiveFixes(kept: filtered.kept, areaGaps: [], breakAfter: live.breakAfter || filtered.breakAfter)
    }

    /// The keys of undos that are decided and not yet in `undone_key`: those of an unfinished run from
    /// `undo_next_ms` on. A day or area deletion may have removed such a point already, and a later import could
    /// otherwise store its key again, under another day or place.
    private struct KeysAwaitingUndo {
        private let runs: [UnfinishedUndo]
        private let statement: Statement

        init(_ db: Database) throws {
            runs = try Row.fetchAll(db, sql: "SELECT id, source, undo_next_ms FROM import_run WHERE undo_next_ms IS NOT NULL")
                .map { UnfinishedUndo(id: $0["id"], source: $0["source"], next: $0["undo_next_ms"]) }
            statement = try db.cachedStatement(sql: "SELECT EXISTS (SELECT 1 FROM import_run_key WHERE import_id = ? AND t_ms = ?)")
        }

        func contains(_ key: StoredPointKey) throws -> Bool {
            try runs.contains { run in
                guard run.source == key.source.rawValue, key.milliseconds >= run.next else { return false }
                return try Bool.fetchOne(statement, arguments: [run.id, key.milliseconds]) ?? false
            }
        }
    }

    /// Finish a covered tail now, so an unfinished delivery keeps no deleted
    /// position: only the gap or the break, and for a Watch the timestamp.
    static func includingPurgedTail(
        _ points: [Point], watch: Bool, state: inout ZoneFilterState, tombstones: [Tombstone]
    ) -> [Point] {
        guard let held = state.held else { return points }
        let covering = tombstones.filter { $0.covers(held) }
        guard !covering.isEmpty else { return points }
        // A day leaves no gap record, so the break the fix carried stays owed. Nor does an area outside a Watch
        // stream: with nothing stored after the fix yet, only the state can carry its break.
        let isArea = covering.contains(where: \.isArea)
        state.previousRawInside = state.previousRawInside || (isArea ? !watch : held.breakBefore)
        state.held = nil
        // The held point's break is dealt with above, or by its area's gap: it must not be passed on a second time,
        // and in a late batch it belongs to the newer stream.
        var tail = held
        tail.breakBefore = false
        return points + [tail]
    }

    /// Removes a covered raw reference from the state of any stream, then guards a Watch delivery's successors. A
    /// Watch stream keeps its timestamp watermark separately from the erased coordinate.
    static func guardAfterPurge(
        _ points: [Point], install: String?, tombstones: [Tombstone], state: inout ZoneFilterState, _ db: Database
    ) throws {
        // An unfinished stream releases its held point on the next edge.
        // Its raw reference must survive until then or the point is lost.
        if state.held == nil, let raw = state.previousRaw, tombstones.contains(where: { $0.covers(raw) }) {
            state.previousRaw = nil
        }
        if let install, !points.isEmpty, let edges = PurgedEdges(tombstones) {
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
        // Nothing of the phone's is stored after the gap yet: the next fix it records has to carry the break.
        if gap.source == .phone && next.isEmpty { state.previousRawInside = true }
        if gap.source == .watch {
            let zones = ZoneSet(circles: try GRDBZoneStore.circles(db))
            for row in next { try PhoneStore.markEligibleBreak(row["id"], zones: zones, db) }
        } else {
            for row in next {
                if let owed = try PhoneStore.markBreak(row["id"], db) { oweInDelivery(after: owed, state: &state) }
            }
        }
    }

    /// Applies a break the live stream owes (`PhoneStore.markRouteBreak`) to the state this delivery is about to save:
    /// to the held point when that follows the marked one, otherwise to the next point stored.
    static func oweInDelivery(after time: Int64, state: inout ZoneFilterState) {
        if let held = state.held, held.timestamp.storeMilliseconds > time {
            state.held?.breakBefore = true
        } else {
            state.previousRawInside = true
        }
    }
}
