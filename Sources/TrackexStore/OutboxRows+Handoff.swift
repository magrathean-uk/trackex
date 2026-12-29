import Foundation
import GRDB

/// A rescue acknowledges its batch while the old background task may still be running. That task has to be cancelled
/// before its landing window can start, so the need to cancel it is stored with the acknowledgement. It is a value of
/// `landing_until_ms`, so no schema change is needed: -1 is migration 0021's, a time is a running window.
extension PhoneStore {
    static let cancellationPending: Int64 = -2

    /// Inside the acknowledgement's transaction.
    static func markCancellationPending(_ id: Int64, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE outbox_operation SET landing_until_ms = ? WHERE id = ? AND kind = 'batch'",
            arguments: [cancellationPending, id])
    }

    /// Batches whose upload task has still to be cancelled, also after a relaunch.
    public func pendingCancellations() async throws -> [Int64] {
        try await writer.read { db in
            // Only an acknowledged batch can wait for this; an index narrows the search by state or by the sentinel.
            try Int64.fetchAll(db, sql: """
                SELECT id FROM outbox_operation
                WHERE state = 'acknowledged' AND kind = 'batch' AND landing_until_ms = ? ORDER BY id
                """, arguments: [Self.cancellationPending])
        }
    }

    /// How long a request may still land on the hub after its transport ended without a reply (#91). The hub commits a
    /// request once it has read the whole body, within its 5 s database busy timeout; two minutes is wide margin for a
    /// slow hub, short enough that a delete held behind it does not keep live points waiting long.
    public static let landingWindow: TimeInterval = 120

    /// A transport that held the batch ended without the hub confirming its request, which may still land: a delete
    /// queued behind the batch is confirmed only by a reply received after `landingWindow` from now
    /// (`acknowledgeDelete`). Nothing when no transport held it.
    static func openLandingWindow(_ id: Int64, nowMs: Int64, _ db: Database) throws {
        let until = nowMs + Int64(landingWindow * 1000)
        try db.execute(sql: """
            UPDATE outbox_operation SET landing_until_ms = MAX(COALESCE(landing_until_ms, 0), ?)
            WHERE id = ? AND kind = 'batch' AND (handed_off = 1 OR landing_until_ms = ?)
            """, arguments: [until, id, cancellationPending])
    }

    /// A batch an earlier build left in flight (marked -1 by migration 0021) may have been submitted with no record of
    /// it: its window opens now, whether or not a task or a zone write later touches it.
    static func openLegacyWindows(nowMs: Int64, _ db: Database) throws {
        try db.execute(
            sql: "UPDATE outbox_operation SET landing_until_ms = ? WHERE landing_until_ms = -1",
            arguments: [nowMs + Int64(landingWindow * 1000)])
    }

    /// No window is longer than `landingWindow`, so a later end was stored while the phone's clock was ahead. It is
    /// lowered, or a delete and everything behind it would wait until that date.
    static func capLandingWindows(nowMs: Int64, _ db: Database) throws {
        let latest = nowMs + Int64(landingWindow * 1000)
        try db.execute(
            sql: "UPDATE outbox_operation SET landing_until_ms = ? WHERE landing_until_ms > ?", arguments: [latest, latest])
    }

    /// Before emptied batches are removed: a refused one that had an earlier request with no reply is retired instead,
    /// so its `landing_until_ms` still holds a delete behind it.
    static func retireEmptiedLandings(_ db: Database) throws {
        try db.execute(sql: """
            UPDATE outbox_operation SET state = 'acknowledged', error_code = NULL
            WHERE kind = 'batch' AND state = 'quarantined' AND landing_until_ms IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM pending_upload WHERE pending_upload.batch_id = outbox_operation.id)
            """)
    }

    /// A background task the outbox cancelled after an in-process rescue confirmed its batch: its own request may
    /// still land (`openLandingWindow`). Also settles a pending cancellation.
    public func cancelledHandoff(_ id: Int64) async throws {
        let nowMs = clock().storeMilliseconds
        try await writer.write { db in try Self.openLandingWindow(id, nowMs: nowMs, db) }
    }
}
