import Foundation
import GRDB
import TrackexCore

/// A repeated Watch batch that carries a break the first copy did not. The Watch sets a damaged batch aside and marks
/// the first point after the gap; when the phone has the batch with that point already, the copy sent again is the only
/// one that says where the points are missing.
extension GRDBPointSink {
    /// Puts the breaks of a repeated batch on what this phone keeps of it: on the held batch, or on the stored points,
    /// which go to the hub again (`PhoneStore.markBreak`). Adds no point and changes nothing for a plain repeat. Returns
    /// whether an upload may have to follow.
    static func takeBreaks(of points: [Point], key: WatchBatchKey, _ db: Database) throws -> Bool {
        guard points.contains(where: \.breakBefore) else { return false }
        if try HeldBatchRows.contains(key, db) {
            try HeldBatchRows.takeBreaks(of: HeldBatch(points: points, breakAfter: false), key: key, db)
            return false
        }
        let install = key.installID.uuidString
        let zones = ZoneSet(circles: try GRDBZoneStore.circles(db))
        let changes = db.totalChangesCount
        var owedAfter: Date?
        for p in points where p.breakBefore {
            let twin = try PointRows.storedByAnotherInstall(p, watchInstall: install, db)
            guard let id = try breakCarrier(of: p, watchInstall: install, twin: twin, db),
                  try Bool.fetchOne(db, sql: "SELECT break_before FROM point WHERE id = ?", arguments: [id]) == false
            else { continue }
            if try hasNoCarrier(id, zones: zones, db) { owedAfter = max(owedAfter ?? p.timestamp, p.timestamp) }
            try PhoneStore.markEligibleBreak(id, zones: zones, db)
        }
        // Read before the debt is written: owing a break queues nothing to upload.
        let queued = db.totalChangesCount != changes
        if let owedAfter { try oweRepeatedBreak(streamKey(.watch(key)), after: owedAfter, zones: zones, db) }
        return queued
    }

    /// Whether stored point `id` may not be sent again (a zone covers it, or its upload was withdrawn) and no stored
    /// Watch fix at or after it can carry its break instead.
    private static func hasNoCarrier(_ id: Int64, zones: ZoneSet, _ db: Database) throws -> Bool {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT t_ms, lat, lon, upload_withdrawn FROM point WHERE id = ? AND source = 'watch'",
            arguments: [id])
        else { return false }
        func hidden(_ row: Row) -> Bool { zones.contains(Coordinate(latitude: row["lat"], longitude: row["lon"])) }
        guard row["upload_withdrawn"] as Bool || hidden(row) else { return false }
        let later = try Row.fetchCursor(db, sql: """
            SELECT lat, lon FROM point WHERE source = 'watch' AND t_ms >= ? AND id != ? AND upload_withdrawn = 0
            """, arguments: [row["t_ms"] as Int64, id])
        while let next = try later.next() {
            if !hidden(next) { return false }
        }
        return true
    }

    /// Owes the break in the form that lasts until a point is emitted: on the held point when it is a later one,
    /// otherwise with no last position, which a sampling gap before the next delivery cannot discard.
    private static func oweRepeatedBreak(_ stream: String, after: Date, zones: ZoneSet, _ db: Database) throws {
        var state = try FilterStateRows.load(stream, db)
        if let held = state.held, held.timestamp > after, !zones.contains(held) {
            state.held?.breakBefore = true
        } else {
            state = ZoneFilterState(previousRaw: nil, previousRawInside: true)
        }
        try FilterStateRows.save(state, stream: stream, db)
    }
}
