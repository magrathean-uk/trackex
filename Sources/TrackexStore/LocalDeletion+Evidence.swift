import GRDB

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
}
