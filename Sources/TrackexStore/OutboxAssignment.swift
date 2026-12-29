import GRDB

extension PhoneStore {
    /// How many pending rows one statement moves into a batch: well under the 999 values that an older SQLite allows.
    static let assignedPerStatement = 250

    /// Puts the pending rows of these points in a batch, in groups, so that a full batch does not hold the writer for
    /// one statement per point. The caller's transaction covers every group.
    static func assign(_ points: some RandomAccessCollection<Int64>, toBatch batch: Int64, _ db: Database) throws {
        var rest = points[...]
        while !rest.isEmpty {
            let group = rest.prefix(assignedPerStatement)
            rest = rest.dropFirst(group.count)
            let update = try db.cachedStatement(sql: """
                UPDATE pending_upload SET batch_id = ? WHERE point_id IN (\(databaseQuestionMarks(count: group.count)))
                """)
            try update.execute(arguments: [batch] + StatementArguments(group))
        }
    }
}
