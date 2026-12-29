import Foundation
import TrackexCore

/// One thing opening the watch's queue had to put right. The decoder's own words stay out of it: they can quote a
/// number from the damaged value, and the diagnostics can be shared.
public enum WatchQueueRepair: Sendable, Equatable {
    /// The main value could not be decoded: it was set aside and the queue went on as a new install. Also when it held
    /// a point without a day: a copy was set aside and the queue went on without that point.
    case mainSetAside
    /// A sealed batch could not be decoded, or carried another number than its file, and was set aside. Also when it
    /// held a point without a day: a copy was set aside and the batch kept its other points.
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
        let highWater = try persistence.loadHighWater() ?? 0
        let witness = try persistence.keepsWitness ? persistence.loadWitness() : nil
        // The highest number either of them has seen.
        let used = max(highWater, witness?.lastSeq ?? 0)
        var repairs: [WatchQueueRepair] = []
        if let main {
            if var snapshot = stored(Snapshot.self, from: main) {
                if holdsUndated(snapshot) {
                    try persistence.keepMainAside()
                    repairs.append(.mainSetAside)
                }
                // Nothing says that this copy is the latest one: it goes on as a new install (#88).
                let renews = persistence.keepsWitness && witness?.installID != snapshot.installID
                // An older copy came back: the numbers above its counter are used already, or it is of another install.
                let rolledBack = used > snapshot.lastSeq || (renews && witness != nil)
                if renews { snapshot.installID = newInstallID() }
                if rolledBack {
                    snapshot.lastSeq = max(snapshot.lastSeq, used)
                    // What it did not yet hold may be lost, so no line is drawn to the next point.
                    endRestoredStream(&snapshot)
                }
                let opened = try joined(snapshot, batches, persistence, repairs)
                if renews || rolledBack { try persistence.save(try encodeMain(opened.snapshot)) }
                return try marked(opened, highWater: highWater, persistence)
            }
            try persistence.setAsideMain()
            repairs.append(.mainSetAside)
        } else if try persistence.hasSetAsideMain() {
            // An earlier opening moved the damaged value and was cut off before the new one was saved.
            repairs.append(.mainSetAside)
        }
        // The first launch, or batches whose main value is gone and with it the install and the last sequence. The
        // batches keep their numbers under a new install, the counter goes on from the highest number known, and the
        // floor tells the phone where it starts.
        let lastSeq = max(batches.keys.max() ?? 0, used)
        var fresh = Snapshot(installID: newInstallID(), lastSeq: lastSeq, pending: [], unacknowledged: [])
        // The pending points went with the main value, also when no batch was waiting.
        if fresh.lastSeq > 0 || !repairs.isEmpty { fresh.owedBreak = true }
        try persistence.save(try encodeMain(fresh))
        return try marked(try joined(fresh, batches, persistence, repairs), highWater: highWater, persistence)
    }

    /// Ends the filter stream of an older copy and owes a break. Its held point may have been released and sent since,
    /// so it must not take that break: it joins the pending points first, with any break already owed. The reset
    /// checkpoint keeps the time taken in, so a tracker state no later than the copy never replaces it; a later one
    /// does, and its held point, not yet in this queue, takes the break. The caller's one main save writes it all.
    private static func endRestoredStream(_ snapshot: inout Snapshot) {
        if let filter = snapshot.filter {
            var through = filter.through
            if var held = filter.held {
                if snapshot.owedBreak ?? false { held.breakBefore = true }
                snapshot.pending.append(held)
                through = max(through ?? held.timestamp.epochMilliseconds, held.timestamp.epochMilliseconds)
            }
            snapshot.filter = FilterCheckpoint(
                ZoneFilterState(previousRaw: nil, previousRawInside: true), consumedThrough: through)
        }
        snapshot.owedBreak = true
    }

    /// The stored batches joined to the main value: batches the main value still lists inline (an older layout)
    /// are written out first, and a batch above `lastSeq` (from a seal that never completed) is discarded.
    private static func joined(
        _ main: Snapshot, _ stored: [Int: Data], _ persistence: any WatchSyncPersistence, _ repairs: [WatchQueueRepair]
    ) throws -> Opened {
        var repairs = repairs
        var sizes = stored.mapValues(\.count)
        let inline = Set(main.unacknowledged.map(\.seq))
        let (usable, damaged) = try separate(
            stored.filter { !inline.contains($0.key) }, lastSeq: main.lastSeq, persistence, repairs: &repairs)
        var byKey = usable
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
        try leaveOutUndated(&snapshot, persistence, repairs: &repairs)
        try splitOversized(&snapshot, sizes: sizes, persistence, repairs: &repairs)
        return (snapshot, repairs)
    }

    /// The stored batches that can be used, and the sequences of those that cannot. The file's number decides: a batch
    /// that carries another one could stand in the queue twice under it, or move the floor.
    private static func separate(
        _ stored: [Int: Data], lastSeq: Int, _ persistence: any WatchSyncPersistence, repairs: inout [WatchQueueRepair]
    ) throws -> (usable: [Int: Batch], damaged: [Int]) {
        var usable: [Int: Batch] = [:]
        var damaged: [Int] = []
        for (seq, data) in stored.sorted(by: { $0.key < $1.key }) {
            let batch = Self.stored(Batch.self, from: data)
            let misnamed = batch.map { $0.seq != seq } ?? false
            if seq > lastSeq, !misnamed {
                try persistence.removeBatch(seq: seq)
            } else if seq > lastSeq {
                // No seal left this here, so its bytes are kept; it was never in the queue, so no break is owed.
                try persistence.setAsideBatch(seq: seq)
                repairs.append(.batchSetAside(seq: seq))
            } else if let batch, !misnamed {
                usable[seq] = batch
            } else {
                damaged.append(seq)
                repairs.append(.batchSetAside(seq: seq))
            }
        }
        return (usable, damaged)
    }

    /// Takes a batch that cannot be used out of the queue. Its number needs no substitute: once every batch below it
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
    /// every moment each point is in a batch that counts. After an interruption before the last write the new batches
    /// are there already, so only points no later batch holds are added. A copy of the whole batch still in transfer
    /// can only send points twice, and the phone keeps one of each.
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
            let later = Set(snapshot.unacknowledged[(index + 1)...].flatMap(\.points))
            let missing = batch.points.dropFirst(parts[0].count).filter { !isHeld($0, in: later) }
            for part in try cut(missing) {
                next.lastSeq += 1
                added.append(Batch(seq: next.lastSeq, points: part))
            }
            repairs.append(.batchSplit(seq: batch.seq, parts: parts.count))
        }
        guard !shortened.isEmpty else { return }
        for batch in added { try persistence.saveBatch(try JSONEncoder().encode(batch), seq: batch.seq) }
        if !added.isEmpty { try persistence.save(try encodeMain(next)) }
        for batch in shortened { try persistence.saveBatch(try JSONEncoder().encode(batch), seq: batch.seq) }
        next.unacknowledged += added
        snapshot = next
    }

    /// Whether `points` hold `point`, also with a break it does not carry (a batch before that copy was set aside).
    private static func isHeld(_ point: Point, in points: Set<Point>) -> Bool {
        var broken = point
        broken.breakBefore = true
        return points.contains(point) || points.contains(broken)
    }
}

/// Points without a day (`Point.hasDay`), which an earlier build could queue. No batch that holds one can be encoded,
/// and the phone waits for its number, so it would hold back every later batch. The rest is kept and sent, and a copy
/// of what was stored stays beside the queue.
extension WatchBatchQueue {
    /// A stored value, also one holding an instant outside years 1 to 9999. An earlier build could write such a time
    /// but nothing can read it back, so it is read as another time without a day, to be left out with the rest.
    static func stored<Value: Decodable>(_ type: Value.Type, from data: Data) -> Value? {
        if let value = try? JSONDecoder().decode(type, from: data) { return value }
        var changed = false
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let readable = redated(object, changed: &changed)
        guard changed, let again = try? JSONSerialization.data(withJSONObject: readable) else { return nil }
        return try? JSONDecoder().decode(type, from: again)
    }

    private static func redated(_ value: Any, changed: inout Bool) -> Any {
        if let array = value as? [Any] { return array.map { redated($0, changed: &changed) } }
        guard var object = value as? [String: Any] else { return value }
        for key in Array(object.keys) { object[key] = object[key].map { redated($0, changed: &changed) } }
        if let text = object["timestamp"] as? String,
           text.hasPrefix("0000-") || text.hasPrefix("-") || text.prefix(while: \.isNumber).count > 4 {
            // The last second of year 9999, 14 hours east: a local date in year 10000.
            object["timestamp"] = "9999-12-31T23:59:59Z"
            object["utc_offset_min"] = 840
            changed = true
        }
        return object
    }

    /// `points` that have a day. A break one left out carried passes to the next one, as in the phone's store.
    static func dated(_ points: [Point], owed: Bool) -> (kept: [Point], owed: Bool) {
        guard owed || !points.allSatisfy(\.hasDay) else { return (points, false) }
        var owed = owed
        var kept: [Point] = []
        for var point in points {
            if owed { point.breakBefore = true }
            owed = !point.hasDay && point.breakBefore
            if point.hasDay { kept.append(point) }
        }
        return (kept, owed)
    }

    /// The same for the checkpoint, whose held point comes after the pending ones.
    private static func dated(_ filter: FilterCheckpoint, owed: Bool) -> (FilterCheckpoint, owed: Bool) {
        var filter = filter
        var owed = owed
        if let held = filter.held, !held.hasDay {
            owed = owed || held.breakBefore
            filter.held = nil
        } else if owed, filter.held != nil {
            filter.held?.breakBefore = true
            owed = false
        }
        if filter.previousRaw?.hasDay == false { filter.previousRaw = nil }
        return (filter, owed)
    }

    private static func holdsUndated(_ snapshot: Snapshot) -> Bool {
        let filter = [snapshot.filter?.previousRaw, snapshot.filter?.held].compactMap { $0 }
        let batched = snapshot.unacknowledged.flatMap(\.points)
        return ![snapshot.pending, batched, filter].allSatisfy { $0.allSatisfy(\.hasDay) }
    }

    /// Removes them from the batches, the pending points and the filter checkpoint. A batch with nothing left goes:
    /// the floor passes its number. The main value is saved first and the batches in descending order, so a break is
    /// on its successor before the point that carried it is gone, and an interrupted run simply repeats.
    private static func leaveOutUndated(
        _ snapshot: inout Snapshot, _ persistence: any WatchSyncPersistence, repairs: inout [WatchQueueRepair]
    ) throws {
        guard holdsUndated(snapshot) else { return }
        var next = snapshot
        var owed = false
        for index in next.unacknowledged.indices {
            (next.unacknowledged[index].points, owed) = dated(next.unacknowledged[index].points, owed: owed)
        }
        (next.pending, owed) = dated(next.pending, owed: owed)
        if let filter = next.filter {
            let cleaned = dated(filter, owed: owed)
            next.filter = cleaned.0
            owed = cleaned.owed
        }
        if owed { next.owedBreak = true }
        if next.withoutBatches != snapshot.withoutBatches { try persistence.save(try encodeMain(next)) }
        for (old, batch) in zip(snapshot.unacknowledged, next.unacknowledged).reversed() where old != batch {
            if !old.points.allSatisfy(\.hasDay) {
                try persistence.keepBatchAside(seq: batch.seq)
                repairs.append(.batchSetAside(seq: batch.seq))
            }
            if batch.points.isEmpty {
                try persistence.removeBatch(seq: batch.seq)
            } else {
                try persistence.saveBatch(try JSONEncoder().encode(batch), seq: batch.seq)
            }
        }
        next.unacknowledged.removeAll { $0.points.isEmpty }
        snapshot = next
    }
}
