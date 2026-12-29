import Foundation
import GRDB
import TrackexCore

/// A break on the last fixes of a repeated Watch batch, all of them deleted since (`passingDeletedBreaks`). No point
/// of the copy is left to take it, so it moves on to what follows in the route of this install. Only the flag moves:
/// no gap record is written and nothing of the deleted fix is kept or sent.
extension GRDBPointSink {
    /// The breaks of a repeated batch, those of its deleted fixes included. Returns whether an upload may have to
    /// follow.
    static func takeRepeatedBreaks(of points: [Point], key: WatchBatchKey, _ db: Database) throws -> Bool {
        // A held batch's copy is filtered by `HeldBatchRows.takeBreaks`, which also keeps a trailing break.
        if try HeldBatchRows.contains(key, db) { return try takeBreaks(of: points, key: key, db) }
        let copy = try passingDeletedBreaks(points, db)
        let queued = try takeBreaks(of: copy.kept, key: key, db)
        guard copy.breakAfter, let last = points.last else { return queued }
        let moved = try takeTrailingBreak(after: last.timestamp, key: key, db)
        return queued || moved
    }

    /// `after`, the time of the batch's last fix, only serves to find what follows it. The break goes on the first
    /// stored fix of the install after it that may be sent, or on the held one when that comes first; with neither,
    /// the stream owes it. Returns whether an upload may have to follow. Safe to repeat.
    static func takeTrailingBreak(after time: Date, key: WatchBatchKey, _ db: Database) throws -> Bool {
        let zones = ZoneSet(circles: try GRDBZoneStore.circles(db))
        let stream = streamKey(.watch(key))
        var state = try FilterStateRows.load(stream, db)
        let held = state.held.flatMap { $0.timestamp > time && !zones.withholds($0) ? $0 : nil }
        let changes = db.totalChangesCount
        // A sent fix that a hub with managed history took cannot go again (`canCarryBreak`). One that has the flag
        // already is read all the same: the route is cut there.
        let later = try Row.fetchCursor(db, sql: """
            SELECT \(PointRows.columns), \(PhoneStore.pendingColumn) FROM point
            WHERE source = 'watch' AND watch_install = ? AND t_ms > ? AND upload_withdrawn = 0 AND event IS NULL
              AND (break_before = 1 OR EXISTS (SELECT 1 FROM pending_upload u WHERE u.point_id = point.id)
                   OR NOT EXISTS (SELECT 1 FROM point_input_position a WHERE a.point_id = point.id))
            ORDER BY t_ms
            """, arguments: [key.installID.uuidString, time.storeMilliseconds])
        while let row = try later.next() {
            if let held, held.timestamp.storeMilliseconds < (row["t_ms"] as Int64) { break }
            if PhoneStore.isBarredFromResend(row, zones: zones) { continue }
            try PhoneStore.setBreak(row["id"], db)
            // A waiting fix that only its accuracy withholds keeps the flag, and so does the next one: the zone may
            // still take the first out of its upload.
            if !zones.withholds(PointRows.point(row)) { return db.totalChangesCount != changes }
        }
        // Read before the debt is written: owing a break queues nothing to upload.
        let queued = db.totalChangesCount != changes
        if held != nil {
            state.held?.breakBefore = true
        } else if let earlier = state.held, earlier.timestamp <= time {
            // The fix held back is older than the deleted ones and still has to be released.
            state.previousRawInside = true
        } else {
            // No last position, which a sampling gap before the next delivery would discard along with the debt.
            state = ZoneFilterState(previousRaw: nil, previousRawInside: true)
        }
        try FilterStateRows.save(state, stream: stream, db)
        return queued
    }
}
