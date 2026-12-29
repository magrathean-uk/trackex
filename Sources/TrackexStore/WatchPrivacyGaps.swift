import Foundation
import GRDB
import TrackexCore

/// Coordinate-free boundaries from a known Watch transfer. A gap remains after its upload is acknowledged,
/// because a later transfer can insert a nearer successor.
enum WatchPrivacyGapRows {
    static func record(install: String, after: Int64, _ db: Database) throws -> Bool {
        try db.execute(sql: """
            INSERT INTO watch_privacy_gap (watch_install, after_ms) VALUES (?, ?)
            ON CONFLICT DO NOTHING
            """, arguments: [install, after])
        guard db.changesCount == 1 else { return false }
        return try queueCarrier(install: install, after: after, db)
    }

    /// Queues the next fix of the install that can take the gap to the hub. A fix already taken as managed input is
    /// passed over. With none, the gap stays pending for a later one.
    static func queueCarrier(install: String, after: Int64, _ db: Database) throws -> Bool {
        let zones = ZoneSet(circles: try GRDBZoneStore.circles(db))
        guard let id = try successor(install: install, after: after, zones: zones, queueable: true, db)
        else { return false }
        try db.execute(sql: "INSERT INTO pending_upload (point_id, batch_id) VALUES (?, NULL) ON CONFLICT DO NOTHING",
                       arguments: [id])
        return db.changesCount == 1
    }

    /// The first fix after the gap that no zone withholds; with `queueable`, one an ordinary upload can also take.
    private static func successor(
        install: String, after: Int64, zones: ZoneSet, queueable: Bool, _ db: Database
    ) throws -> Int64? {
        let rows = try Row.fetchCursor(db, sql: """
            SELECT \(PointRows.columns) FROM point
            WHERE source = 'watch' AND watch_install = ? AND t_ms > ? AND upload_withdrawn = 0
            ORDER BY t_ms
            """, arguments: [install, after])
        while let row = try rows.next() {
            if zones.withholds(PointRows.point(row)) { continue }
            let id: Int64 = row["id"]
            if try !queueable || PhoneStore.canCarryBreak(id, db) { return id }
        }
        return nil
    }

    /// The points of `rows` (`PointRows.columns`), in their order, with a break on the first eligible fix after each
    /// gap. That fix is looked for in the whole history, also when `rows` is one day or the newest few, so an earlier
    /// row outside them keeps the break. The zones are read once: the caller's read is one snapshot of the store.
    static func points(_ rows: some Sequence<Row>, _ db: Database) throws -> [Point] {
        let read = rows.map { (id: $0["id"] as Int64, point: PointRows.point($0)) }
        let installs = Set(read.compactMap { $0.point.source == .watch ? $0.point.uploadDeviceID : nil })
        var successors: Set<Int64> = []
        var zones: ZoneSet?
        for install in installs {
            let gaps = try Int64.fetchAll(db, sql: "SELECT after_ms FROM watch_privacy_gap WHERE watch_install = ?",
                                          arguments: [install])
            for gap in gaps {
                let current = try zones ?? ZoneSet(circles: GRDBZoneStore.circles(db))
                zones = current
                let next = try successor(install: install, after: gap, zones: current, queueable: false, db)
                if let next { successors.insert(next) }
            }
        }
        return read.map { id, point in
            guard successors.contains(id) else { return point }
            var result = point
            result.breakBefore = true
            return result
        }
    }

    static func pending(for points: [Point], _ db: Database) throws -> [WatchPrivacyGap] {
        var latest: [String: Int64] = [:]
        for point in points where point.source == .watch {
            guard let install = point.uploadDeviceID else { continue }
            let time = point.timestamp.storeMilliseconds
            latest[install] = max(latest[install] ?? time, time)
        }
        return try pending(before: latest, db)
    }

    /// The same for the points a batch still holds, without reading them: only the latest time of each known Watch
    /// install counts.
    static func pending(inBatch id: Int64, _ db: Database) throws -> [WatchPrivacyGap] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT point.watch_install AS install, MAX(point.t_ms) AS latest
            FROM pending_upload JOIN point ON point.id = pending_upload.point_id
            WHERE pending_upload.batch_id = ? AND point.source = 'watch' AND point.watch_install IS NOT NULL
            GROUP BY point.watch_install
            """, arguments: [id])
        return try pending(before: Dictionary(uniqueKeysWithValues: rows.map { ($0["install"], $0["latest"]) }), db)
    }

    /// The unconfirmed gaps of each install that lie before the given time, strictly.
    private static func pending(before latest: [String: Int64], _ db: Database) throws -> [WatchPrivacyGap] {
        var result: [WatchPrivacyGap] = []
        for (install, time) in latest {
            let markers = try Int64.fetchAll(db, sql: """
                SELECT after_ms FROM watch_privacy_gap WHERE watch_install = ? AND pending = 1 AND after_ms < ?
                """, arguments: [install, time])
            result.append(contentsOf: markers.map { WatchPrivacyGap(deviceID: install, afterMilliseconds: $0) })
        }
        return result.sorted { ($0.deviceID, $0.afterMilliseconds) < ($1.deviceID, $1.afterMilliseconds) }
    }
}

extension Schema {
    static func registerWatchPrivacyGapMigration(_ m: inout DatabaseMigrator) {
        m.registerMigration("0025-watch-privacy-gaps") { db in
            try db.execute(sql: """
                CREATE TABLE watch_privacy_gap (
                    watch_install TEXT NOT NULL, after_ms INTEGER NOT NULL,
                    pending INTEGER NOT NULL DEFAULT 1 CHECK (pending IN (0, 1)),
                    PRIMARY KEY (watch_install, after_ms)
                ) WITHOUT ROWID;
                """)
        }
    }
}
