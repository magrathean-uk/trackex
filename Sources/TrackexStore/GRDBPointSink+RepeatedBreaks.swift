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
        for p in points where p.breakBefore {
            let twin = try PointRows.storedByAnotherInstall(p, watchInstall: install, db)
            guard let id = try breakCarrier(of: p, watchInstall: install, twin: twin, db),
                  try Bool.fetchOne(db, sql: "SELECT break_before FROM point WHERE id = ?", arguments: [id]) == false
            else { continue }
            try PhoneStore.markEligibleBreak(id, zones: zones, db)
        }
        return db.totalChangesCount != changes
    }
}
