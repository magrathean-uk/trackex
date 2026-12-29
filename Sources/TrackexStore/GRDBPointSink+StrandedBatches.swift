import Foundation
import GRDB
import TrackexCore

/// Watch batches held above a gap that nothing will close: the Watch was erased, replaced or lost its app before the
/// missing batch reached the phone. Both releases write the points through the normal filters, with a break in place
/// of each gap, and leave `acked_seq` below the gap: the Watch deletes what is acknowledged, so a missing batch is
/// never acknowledged unseen, and one that does arrive later is still committed. A batch older than what its stream
/// has taken in carries the break itself, so the newer route is not split.
extension GRDBPointSink {
    /// How long a batch may wait for the one below it before it is written without it. The Watch sends an
    /// unacknowledged batch again far sooner while it can.
    static let heldLimit: TimeInterval = 24 * 3600

    /// A batch from one Watch install releases what every other install left held: only one Watch is in use at a time.
    func releaseReplaced(by origin: PointOrigin, nowMs: Int64, _ db: Database) throws -> PointSinkReceipt {
        guard case .watch(let key) = origin else { return PointSinkReceipt() }
        return try releaseHeld(where: "install_id != ?", [key.installID.uuidString], nowMs: nowMs, db)
    }

    /// Releases every held batch of an install that has one waiting longer than `heldLimit`. Runs when the store opens,
    /// for a Watch that no other one replaced.
    func releaseOverdue(nowMs: Int64, _ db: Database) throws {
        _ = try releaseHeld(
            where: "install_id IN (SELECT install_id FROM watch_held WHERE received_ms < ?)",
            [nowMs - Int64(Self.heldLimit * 1000)], nowMs: nowMs, db)
    }

    /// Writes a batch taken from the held rows, with the trailing break it was held with.
    func write(
        _ held: (batch: HeldBatch, acceptance: HubInputAcceptance?), key: WatchBatchKey, endOfStream: Bool,
        into receipt: inout PointSinkReceipt, _ db: Database
    ) throws {
        let overtaken = try Self.isOvertaken(held.batch, key: key, db)
        try write(held.batch.points, stream: Self.streamKey(.watch(key)), watchInstall: key.installID.uuidString,
                  endOfStream: endOfStream, inputAcceptance: held.acceptance,
                  breakAfterLast: held.batch.breakAfter && !overtaken, into: &receipt, db)
    }

    /// An emptied batch has no time to judge lateness by. With the one above it written already, it is older than
    /// the stream, and that one carries the break.
    private static func isOvertaken(_ batch: HeldBatch, key: WatchBatchKey, _ db: Database) throws -> Bool {
        try batch.points.isEmpty && isRecorded(WatchBatchKey(installID: key.installID, seq: key.seq + 1), db)
    }

    private func releaseHeld(
        where condition: String, _ arguments: StatementArguments, nowMs: Int64, _ db: Database
    ) throws -> PointSinkReceipt {
        var receipt = PointSinkReceipt()
        let rows = try Row.fetchAll(
            db, sql: "SELECT install_id, seq FROM watch_held WHERE \(condition) ORDER BY install_id, seq", arguments: arguments)
        for row in rows {
            let install: String = row["install_id"]
            guard let installID = UUID(uuidString: install) else { continue }
            let key = WatchBatchKey(installID: installID, seq: row["seq"])
            guard let held = try HeldBatchRows.take(key, db) else { continue }
            let stream = Self.streamKey(.watch(key))
            var points = held.batch.points
            let late = try Self.isLate(points, watermark: FilterStateRows.checkpoint(stream, db).watermark)
            // Points are missing between the last batch written and this one, so no line may join them.
            if try !Self.isRecorded(WatchBatchKey(installID: installID, seq: key.seq - 1), db),
               try !Self.isOvertaken(held.batch, key: key, db) {
                if late {
                    points[0].breakBefore = true
                } else {
                    try FilterStateRows.oweBreak(stream, db)
                }
            }
            // A late batch is filtered on its own, so it is always finished: the stream stays where it was.
            var batch = held.batch
            batch.points = points
            try write((batch, held.acceptance), key: key,
                      endOfStream: late || (batch.endOfStream ?? true), into: &receipt, db)
            _ = try record(key, nowMs: nowMs, db)
        }
        return receipt
    }
}

extension PointSinkReceipt {
    /// This receipt with the points another Watch install's released batches stored, so the caller sends them too.
    func adding(_ released: PointSinkReceipt) -> PointSinkReceipt {
        var result = self
        result.stored += released.stored
        result.droppedInZone += released.droppedInZone
        result.droppedByTombstone += released.droppedByTombstone
        result.duplicates += released.duplicates
        result.droppedWithoutDate += released.droppedWithoutDate
        result.queuedGapCarrier = queuedGapCarrier || released.queuedGapCarrier
        return result
    }
}
