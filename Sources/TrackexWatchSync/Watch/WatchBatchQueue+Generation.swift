import Foundation
import TrackexCore

/// Telling an older copy of the queue from the current one before a number is used again (#88).
///
/// The phone takes a repeated `(installID, seq)` for a repeated batch, so a number must never carry new points twice.
/// The highest sequence saved is therefore also kept apart from the main value, and is written before a new batch is
/// returned for sending. A main value that comes back with a lower counter goes on from that mark, under the same
/// install. The phone's acknowledgement needs no rule of its own for this: it can arrive before or after the new
/// batch, and it only ever covers lower numbers.
///
/// Without a mark (a queue from an earlier build), or when the mark came back together with the main value, only the
/// acknowledgement above the counter shows the rollback (`acknowledge`).
extension WatchBatchQueue {
    /// Raises the mark to the opened counter before the queue can send anything. It never goes down.
    static func marked(_ opened: Opened, highWater: Int, _ persistence: any WatchSyncPersistence) throws -> Opened {
        if opened.snapshot.lastSeq > highWater { try persistence.saveHighWater(opened.snapshot.lastSeq) }
        return opened
    }
}
