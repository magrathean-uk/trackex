import Foundation
import TrackexCore

/// What the queue last was: its install and the highest number it has saved. It is kept outside the queue's folder, so
/// a copy of that whole folder cannot take it back (#88). It holds no points and no positions.
public struct WatchQueueWitness: Codable, Equatable, Sendable {
    public var installID: UUID
    public var lastSeq: Int

    public init(installID: UUID, lastSeq: Int) {
        self.installID = installID
        self.lastSeq = lastSeq
    }
}

/// Where the witness is kept.
public protocol WatchQueueWitnessing: Sendable {
    /// False where there is no place apart from the queue: the two calls below are then never made.
    var keepsWitness: Bool { get }
    /// Nil when none was saved or what is there cannot be decoded; a value that cannot be read throws.
    func loadWitness() throws -> WatchQueueWitness?
    func saveWitness(_ witness: WatchQueueWitness) throws
}

/// Telling an older copy of the queue from the current one before a number is used again (#88).
///
/// The phone takes a repeated `(installID, seq)` for a repeated batch, so a number must never carry new points twice.
/// Its acknowledgement cannot show this in time: once the new batch has the number the phone committed, an
/// acknowledgement of the old batch deletes the new one. So opening decides, before the queue can send anything.
///
/// - The highest number saved is also kept apart from the main value (the high-water mark, in the queue's folder) and
///   in the witness (outside it). Both are written before a new batch is returned for sending. A copy with a lower
///   counter goes on from the higher number.
/// - A witness for another install says the copy is from another generation of the queue, and no witness says nothing
///   at all (a queue from an earlier build, or a copy of its folder in a new container). The queue then goes on as a
///   new install, once. The waiting batches keep their numbers, and an acknowledgement for the old install deletes
///   nothing.
///
/// Where the witness came back together with the queue, or an earlier build ran after a copy came back, only the
/// acknowledgement above the counter shows the rollback (`acknowledge`).
extension WatchBatchQueue {
    /// Raises the mark to the opened counter and brings the witness up to date before the queue can send anything. The
    /// mark never goes down.
    static func marked(_ opened: Opened, highWater: Int, _ persistence: any WatchSyncPersistence) throws -> Opened {
        if opened.snapshot.lastSeq > highWater { try persistence.saveHighWater(opened.snapshot.lastSeq) }
        try saveWitness(of: opened.snapshot, persistence)
        return opened
    }

    /// Saves the witness of `snapshot` unless it says that already.
    static func saveWitness(of snapshot: Snapshot, _ persistence: any WatchSyncPersistence) throws {
        guard persistence.keepsWitness else { return }
        let current = WatchQueueWitness(installID: snapshot.installID, lastSeq: snapshot.lastSeq)
        if try persistence.loadWitness() != current { try persistence.saveWitness(current) }
    }
}
