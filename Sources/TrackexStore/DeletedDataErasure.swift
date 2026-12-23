import GRDB

/// Deleted rows are overwritten, not only unlinked, so a copy of the database file does not hold the coordinates of a
/// day, an area or an import the owner deleted. The hub does the same.
extension PhoneStore {
    /// SQLite writes zeros over whatever a write frees. The setting belongs to a connection, not to the file.
    static func configuration() -> Configuration {
        var configuration = Configuration()
        configuration.prepareDatabase { db in try db.execute(sql: "PRAGMA secure_delete = ON") }
        return configuration
    }

    /// The largest database rewritten when it opens, in bytes. Recording waits for the store, and a larger one could
    /// hold up a launch for many seconds.
    static let rewriteLimit: Int64 = 128 * 1024 * 1024

    /// The `user_version` of a file with nothing readable left in its free space. The migrations do not use that field.
    static let erasedVersion = 1

    /// Rewrites a database from a build that only unlinked what it deleted, once. SQLite does that in a temporary file
    /// and rolls an interrupted copy back, so a full disk or a killed launch leaves the store as it was and the next
    /// launch tries again. The store never fails to open over it.
    static func overwriteFreeSpace(_ writer: DatabaseQueue, createdNow: Bool, limit: Int64 = rewriteLimit) {
        try? writer.writeWithoutTransaction { db in
            guard try Int.fetchOne(db, sql: "PRAGMA user_version") == 0 else { return }
            if !createdNow {
                let pages = try Int64.fetchOne(db, sql: "PRAGMA page_count") ?? 0
                let pageSize = try Int64.fetchOne(db, sql: "PRAGMA page_size") ?? 0
                guard pages * pageSize <= limit else { return }
                try db.execute(sql: "VACUUM")
            }
            try db.execute(sql: "PRAGMA user_version = \(erasedVersion)")
        }
    }
}
