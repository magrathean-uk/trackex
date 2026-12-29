import Foundation
import TrackexCore

/// One thing opening the watch's queue had to put right. The decoder's own words stay out of it: they can quote a
/// number from the damaged value, and the diagnostics can be shared.
public enum WatchQueueRepair: Sendable, Equatable {
    /// The main value could not be decoded: it was set aside and the queue went on as a new install.
    case mainSetAside
    /// A sealed batch could not be decoded and was set aside.
    case batchSetAside(seq: Int)
    /// A sealed batch was too large to send: it kept its first points, the others went into new batches.
    case batchSplit(seq: Int, parts: Int)
}

/// Opening the queue. A value that cannot be read (the file is locked before the first unlock) throws, and the
/// caller tries again. One that is read but cannot be decoded never will be: it is set aside, and the queue opens
/// with the rest. Every step here can be interrupted; the next opening then finds the same fault and repeats it.
extension WatchBatchQueue {
    typealias Opened = (snapshot: Snapshot, repairs: [WatchQueueRepair])

    static func opened(_ persistence: any WatchSyncPersistence, newInstallID: () -> UUID) throws -> Opened {
        // Read before anything is moved: an unreadable batch leaves every value where it is.
        let main = try persistence.load(), batches = try persistence.loadBatches()
        var repairs: [WatchQueueRepair] = []
        if let main {
            if let snapshot = try? JSONDecoder().decode(Snapshot.self, from: main) {
                return try joined(snapshot, batches, persistence, repairs)
            }
            try persistence.setAsideMain()
            repairs.append(.mainSetAside)
        } else if try persistence.hasSetAsideMain() {
            // An earlier opening moved the damaged value and was cut off before the new one was saved.
            repairs.append(.mainSetAside)
        }
        // The first launch, or batches whose main value is gone and with it the install and the last sequence. The
        // batches keep their numbers under a new install, and the floor tells the phone where it starts.
        var fresh = Snapshot(installID: newInstallID(), lastSeq: batches.keys.max() ?? 0, pending: [], unacknowledged: [])
        // The pending points went with the main value, also when no batch was waiting.
        if fresh.lastSeq > 0 || !repairs.isEmpty { fresh.owedBreak = true }
        try persistence.save(try encodeMain(fresh))
        return try joined(fresh, batches, persistence, repairs)
    }

    /// The stored batches joined to the main value: batches the main value still lists inline (an older layout)
    /// are written out first, and a batch above `lastSeq` (from a seal that never completed) is discarded.
    private static func joined(
        _ main: Snapshot, _ stored: [Int: Data], _ persistence: any WatchSyncPersistence, _ repairs: [WatchQueueRepair]
    ) throws -> Opened {
        var repairs = repairs
        var byKey: [Int: Batch] = [:]
        var sizes = stored.mapValues(\.count)
        var damaged: [Int] = []
        let inline = Set(main.unacknowledged.map(\.seq))
        for (seq, data) in stored.sorted(by: { $0.key < $1.key }) where !inline.contains(seq) {
            guard seq <= main.lastSeq else {
                try persistence.removeBatch(seq: seq)
                continue
            }
            if let batch = try? JSONDecoder().decode(Batch.self, from: data) {
                byKey[seq] = batch
            } else {
                damaged.append(seq)
                repairs.append(.batchSetAside(seq: seq))
            }
        }
        if !main.unacknowledged.isEmpty {
            // The inline list is the truth for its sequences; a batch only stored separately (written by this layout
            // before a rollback) stays as well, and at worst the phone sees it again as a repeat.
            for batch in main.unacknowledged {
                let data = try JSONEncoder().encode(batch)
                try persistence.saveBatch(data, seq: batch.seq)
                sizes[batch.seq] = data.count
                byKey[batch.seq] = batch
            }
            try persistence.save(try encodeMain(main))
        }
        var snapshot = main
        snapshot.unacknowledged = byKey.keys.sorted().compactMap { byKey[$0] }
        for seq in damaged { try setAside(seq, in: &snapshot, persistence) }
        try splitOversized(&snapshot, sizes: sizes, persistence, repairs: &repairs)
        return (snapshot, repairs)
    }

    /// Takes a batch that cannot be decoded out of the queue. Its number needs no substitute: once every batch below it
    /// is acknowledged, the floor passes it and the phone stops waiting. Its fixes are missing, so the next point kept
    /// starts a new segment; that is saved first, because nothing shows the gap once the batch is gone.
    private static func setAside(_ seq: Int, in snapshot: inout Snapshot, _ persistence: any WatchSyncPersistence) throws {
        if let index = snapshot.unacknowledged.firstIndex(where: { $0.seq > seq && !$0.points.isEmpty }) {
            snapshot.unacknowledged[index].points[0].breakBefore = true
            let next = snapshot.unacknowledged[index]
            try persistence.saveBatch(try JSONEncoder().encode(next), seq: next.seq)
        } else {
            if snapshot.pending.isEmpty { snapshot.owedBreak = true } else { snapshot.pending[0].breakBefore = true }
            try persistence.save(try encodeMain(snapshot))
        }
        try persistence.setAsideBatch(seq: seq)
    }

    /// Splits each batch an older build sealed too large to send: the phone waits for it, so it holds back every later
    /// one. It keeps its number and its first points, and the others follow in new batches at the end.
    ///
    /// The batches between are not renumbered. The phone may hold them already under their numbers and would then
    /// acknowledge the new content without storing it. Points that arrive out of order it puts in their place.
    ///
    /// The new batches are written first, then the main value that makes them count, then the shortened batch, so at
    /// every moment each point is in a batch that counts. An interruption before the last write, or a copy of the
    /// whole batch still in transfer, can only send points twice, and the phone keeps one of each.
    private static func splitOversized(
        _ snapshot: inout Snapshot, sizes: [Int: Int], _ persistence: any WatchSyncPersistence,
        repairs: inout [WatchQueueRepair]
    ) throws {
        var next = snapshot
        var added: [Batch] = [], shortened: [Batch] = []
        for (index, batch) in snapshot.unacknowledged.enumerated() {
            // The stored size is close to the body's, so only a batch near the limit is measured point by point.
            guard let size = sizes[batch.seq], size > maxBodyBytes - bodyOverheadBytes else { continue }
            let parts = try cut(batch.points)
            guard parts.count > 1 else { continue }
            next.unacknowledged[index].points = parts[0]
            shortened.append(next.unacknowledged[index])
            for part in parts.dropFirst() {
                next.lastSeq += 1
                added.append(Batch(seq: next.lastSeq, points: part))
            }
            repairs.append(.batchSplit(seq: batch.seq, parts: parts.count))
        }
        guard !added.isEmpty else { return }
        for batch in added { try persistence.saveBatch(try JSONEncoder().encode(batch), seq: batch.seq) }
        try persistence.save(try encodeMain(next))
        for batch in shortened { try persistence.saveBatch(try JSONEncoder().encode(batch), seq: batch.seq) }
        next.unacknowledged += added
        snapshot = next
    }
}
