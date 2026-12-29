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
            let orphaned = try hasNoCarrier(id, zones: zones, db)
            try PhoneStore.markEligibleBreak(id, zones: zones, db)
            // A gap of this install recorded at the fix carries the break already; the stream must not owe it too.
            if try orphaned && !hasGap(install: install, at: p.timestamp, db) {
                owedAfter = max(owedAfter ?? p.timestamp, p.timestamp)
            }
        }
        // Read before the debt is written: owing a break queues nothing to upload.
        let queued = db.totalChangesCount != changes
        if let owedAfter { try oweRepeatedBreak(streamKey(.watch(key)), after: owedAfter, zones: zones, db) }
        return queued
    }

    private static func hasGap(install: String, at time: Date, _ db: Database) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM watch_privacy_gap WHERE watch_install = ? AND after_ms = ?)",
            arguments: [install, time.storeMilliseconds]) ?? false
    }

    /// Whether stored point `id` may not be sent again (a zone covers it, or its upload was withdrawn) and no stored
    /// Watch fix at or after it can carry its break instead: one that may be sent and that an ordinary upload can take
    /// (`PhoneStore.canCarryBreak`).
    private static func hasNoCarrier(_ id: Int64, zones: ZoneSet, _ db: Database) throws -> Bool {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT t_ms, upload_withdrawn, \(PhoneStore.resendColumns) FROM point WHERE id = ? AND source = 'watch'",
            arguments: [id])
        else { return false }
        func hidden(_ row: Row) -> Bool { PhoneStore.isBarredFromResend(row, zones: zones) }
        guard row["upload_withdrawn"] as Bool || hidden(row) else { return false }
        let later = try Row.fetchCursor(db, sql: """
            SELECT id, \(PhoneStore.resendColumns) FROM point
            WHERE source = 'watch' AND t_ms >= ? AND id != ? AND upload_withdrawn = 0
            """, arguments: [row["t_ms"] as Int64, id])
        while let next = try later.next() {
            if try !hidden(next) && PhoneStore.canCarryBreak(next["id"], db) { return false }
        }
        return true
    }

    /// Owes the break in the form that lasts until a point is emitted: on the held point when it is a later one,
    /// otherwise with no last position, which a sampling gap before the next delivery cannot discard.
    private static func oweRepeatedBreak(_ stream: String, after: Date, zones: ZoneSet, _ db: Database) throws {
        var state = try FilterStateRows.load(stream, db)
        if let held = state.held, held.timestamp > after, !zones.withholds(held) {
            state.held?.breakBefore = true
        } else {
            state = ZoneFilterState(previousRaw: nil, previousRawInside: true)
        }
        try FilterStateRows.save(state, stream: stream, db)
    }
}

extension PhoneStore {
    /// The columns `isBarredFromResend` reads, of a `point` row.
    static let resendColumns = """
        lat, lon, horizontal_accuracy, source, synthetic,
        EXISTS (SELECT 1 FROM pending_upload u WHERE u.point_id = point.id) AS pending
        """

    /// Whether a stored point may not be queued for the hub to carry a break: it lies inside a zone, or it is not
    /// queued already and the zones withhold it (`ZoneSet.withholds`). One still waiting to go keeps its upload.
    static func isBarredFromResend(_ row: Row, zones: ZoneSet) -> Bool {
        let coordinate = Coordinate(latitude: row["lat"], longitude: row["lon"])
        if zones.contains(coordinate) { return true }
        guard !(row["pending"] as Bool), let source = PointSource(rawValue: row["source"]) else { return false }
        var point = Point(
            timestamp: Date(timeIntervalSince1970: 0), utcOffsetMinutes: 0, latitude: coordinate.latitude,
            longitude: coordinate.longitude, altitude: nil, horizontalAccuracy: row["horizontal_accuracy"],
            speed: -1, course: -1, source: source)
        point.synthetic = row["synthetic"]
        return zones.withholds(point)
    }
}
