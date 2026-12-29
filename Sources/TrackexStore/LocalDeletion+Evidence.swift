import GRDB
import TrackexCore

/// What keeps a removed fix out when its tombstone cannot: the tombstone covers only what is older than the deletion.
/// Written in the delete's transaction, before the points go.
extension PhoneStore {
    static func keepEvidence(ofDay day: String?, timedFrom deletedMs: Int64, _ db: Database) throws {
        try db.execute(sql: """
            INSERT OR IGNORE INTO deleted_fix (t_ms, source, day, area)
            SELECT t_ms, source, day, 0 FROM point WHERE day = ? AND t_ms >= ?
            """, arguments: [day, deletedMs])
    }

    /// The same for the points of an area delete, by their ids.
    static func keepEvidence(ofAreaPoints ids: ArraySlice<Int64>, timedFrom deletedMs: Int64, _ db: Database) throws {
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        try db.execute(sql: """
            INSERT OR IGNORE INTO deleted_fix (t_ms, source, day, area)
            SELECT t_ms, source, day, 1 FROM point WHERE t_ms >= ? AND id IN (\(placeholders))
            """, arguments: [deletedMs] + StatementArguments(ids))
    }

    /// The fixes a delete finds outside `point`, in held batches and filter states, get the same keys, so a Watch that
    /// sends one again is refused. A day's are removed here whatever their time, as its stored points are; an area's
    /// are removed by the scrub that follows. Run before either removes them.
    static func keepUnstoredEvidence(of target: DeletionTarget, timedFrom deletedMs: Int64, _ db: Database) throws {
        let day: LocalDay?, zones: ZoneSet?
        switch target {
        case .day(let localDay):
            day = localDay
            zones = nil
        case .area(let circle):
            day = nil
            zones = ZoneSet(circles: [circle])
        }
        let insert = try db.cachedStatement(sql: "INSERT OR IGNORE INTO deleted_fix (t_ms, source, day, area) VALUES (?, ?, ?, ?)")
        for p in try HeldBatchRows.points(db) + FilterStateRows.points(db) {
            guard p.timestamp.storeMilliseconds >= deletedMs, let pointDay = p.calendarDay,
                  day.map({ $0 == pointDay }) ?? (zones?.contains(p) ?? false)
            else { continue }
            try insert.execute(arguments: [p.timestamp.storeMilliseconds, p.source.rawValue, pointDay.description, zones != nil])
        }
        guard let day else { return }
        try HeldBatchRows.drop(day: day, db)
        try FilterStateRows.drop(day: day, db)
    }
}
