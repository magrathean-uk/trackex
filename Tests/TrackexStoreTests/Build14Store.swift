import Foundation
import GRDB
import TrackexCore
@testable import TrackexStore

/// The store build 14 left at `path`: migrated up to 0018 and no further, with `pending` in a batch in flight and, when
/// given, the delete of `day` queued behind that batch. Returns the batch's operation id.
@discardableResult
func makeBuild14Store(at path: String, pending: [Point], deleting day: LocalDay? = nil) throws -> Int64 {
    let queue = try DatabaseQueue(path: path)
    try Schema.migrator.migrate(queue, upTo: "0018-point-watch-install")
    let nowMs = Date(timeIntervalSince1970: noonDay1).storeMilliseconds
    try queue.write { db in
        try db.execute(
            sql: "INSERT INTO outbox_operation (id, kind, state, created_ms) VALUES (1, 'batch', 'in_flight', ?)", arguments: [nowMs])
        for p in pending {
            try db.execute(sql: """
                INSERT INTO point (t_ms, utc_offset_min, day, lat, lon, altitude, horizontal_accuracy, speed, course,
                    source, synthetic, break_before, keep)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [
                    p.timestamp.storeMilliseconds, p.utcOffsetMinutes, p.day.description, p.latitude, p.longitude, p.altitude,
                    p.horizontalAccuracy, p.speed, p.course, p.source.rawValue, p.synthetic, p.breakBefore, p.keep
                ])
            try db.execute(sql: "INSERT INTO pending_upload (point_id, batch_id) VALUES (?, 1)", arguments: [db.lastInsertedRowID])
        }
        if let day {
            try db.execute(sql: """
                INSERT INTO outbox_operation (id, kind, state, created_ms, delete_day, local_deleted)
                VALUES (2, 'delete', 'queued', ?, ?, 3)
                """, arguments: [nowMs, day.description])
            try db.execute(
                sql: "INSERT INTO tombstone (kind, day, deleted_ms, operation_id) VALUES ('day', ?, ?, 2)",
                arguments: [day.description, nowMs])
        }
    }
    try queue.close()
    return 1
}
