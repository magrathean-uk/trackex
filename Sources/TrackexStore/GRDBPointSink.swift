import Foundation
import GRDB
import TrackexCore

/// The `PointSink` implementation over `PhoneStore` (interfaces 7 and 8, docs/api/swift-seams.md).
///
/// One `commit` is one write transaction: repeated-batch check, zones through `ZoneFiltering` with
/// the stream's persisted `ZoneFilterState`, tombstones, points with markers and one pending-upload
/// row each, the new filter state and, for a watch batch, the `(install_id, seq)` record and the
/// new contiguous `acked_seq`. A throw anywhere rolls all of it back.
///
/// A watch batch above a gap (`seq > acked_seq + 1`) is held as it arrived, before any filtering,
/// and does not move `acked_seq`; the commit that closes the gap writes it, and every held batch
/// that follows on, in sequence order through the stream's one filter state. So arrival order
/// never adds rim points or breaks. A batch at or below `acked_seq` is a repeat only when this phone
/// committed it (at or below `committed_seq`, or recorded); otherwise, below a watch floor, it is committed.
public struct GRDBPointSink: PointSink {
    let store: PhoneStore

    public init(store: PhoneStore) {
        self.store = store
    }

    public func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let nowMs = store.clock().storeMilliseconds
        return try await store.writer.write { db in
            try self.commit(points, origin: origin, endOfStream: endOfStream, nowMs: nowMs, db)
        }
    }

    public func ackedSeq(installID: UUID) async throws -> Int {
        try await store.writer.read { db in try Self.ackedSeq(installID, db) }
    }

    public func raiseFloor(installID: UUID, ackedThrough: Int) async throws -> PointSinkReceipt {
        let nowMs = store.clock().storeMilliseconds
        return try await store.writer.write { db in
            try self.raiseFloor(installID, ackedThrough: ackedThrough, nowMs: nowMs, db)
        }
    }

    // MARK: Transaction body

    private func commit(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool, nowMs: Int64, _ db: Database
    ) throws -> PointSinkReceipt {
        guard case .watch(let key) = origin else {
            var receipt = PointSinkReceipt()
            try store.step(.batchChecked)
            try write(points, stream: Self.streamKey(origin), endOfStream: endOfStream, into: &receipt, db)
            return receipt
        }
        guard (1...Contract.maxWatchSeq).contains(key.seq) else { throw StoreError.invalidSequence(key.seq) }
        let (current, committed) = try Self.ackRow(key.installID, db)
        // Only a batch this phone has a record of committing is a repeat (DEC-056 fix): one at or below a floor that
        // this phone never committed goes through the normal filtered path below.
        if try key.seq <= committed || Self.isRecorded(key, db) || HeldBatchRows.contains(key, db) {
            return PointSinkReceipt(ackedSeq: current, repeatedBatch: true)
        }
        try store.step(.batchChecked)
        var receipt = PointSinkReceipt()
        let stream = Self.streamKey(origin)
        let install = key.installID.uuidString
        if key.seq <= current {
            // Below the watch's floor: committed and recorded; the acknowledgement already covers it.
            try write(points, stream: stream, watchInstall: install, endOfStream: endOfStream, into: &receipt, db)
            receipt.ackedSeq = try record(key, nowMs: nowMs, db)
            return receipt
        }
        guard key.seq == current + 1 else {
            // A later batch that arrives first is held, unfiltered, until the gap below it closes, so
            // `ZoneFilter` sees the stream in sequence order whatever the arrival order.
            try HeldBatchRows.hold(key, points: points, nowMs: nowMs, db)
            try store.step(.batchHeld)
            return PointSinkReceipt(ackedSeq: current)
        }
        try write(points, stream: stream, watchInstall: install, endOfStream: endOfStream, into: &receipt, db)
        var acked = try record(key, nowMs: nowMs, db)
        // The gap is closed: commit every held batch that now follows on, in sequence order.
        while let held = try HeldBatchRows.take(WatchBatchKey(installID: key.installID, seq: acked + 1), db) {
            try write(held, stream: stream, watchInstall: install, endOfStream: endOfStream, into: &receipt, db)
            acked = try record(WatchBatchKey(installID: key.installID, seq: acked + 1), nowMs: nowMs, db)
        }
        receipt.ackedSeq = acked
        return receipt
    }

    /// The watch's floor (DEC-056): batches `1...ackedThrough` were acknowledged by a phone and deleted on the
    /// watch, so a held batch at or below it waits for a gap that will never close. Stores the floor, commits
    /// those held batches in sequence order, then every held batch that follows on, as a gap-closing commit does.
    /// Each one committed is recorded, so only those are repeats later; `committed_seq` does not move.
    private func raiseFloor(_ installID: UUID, ackedThrough: Int, nowMs: Int64, _ db: Database) throws -> PointSinkReceipt {
        guard (0...Contract.maxWatchSeq).contains(ackedThrough) else { throw StoreError.invalidSequence(ackedThrough) }
        let (current, committed) = try Self.ackRow(installID, db)
        guard ackedThrough > current else { return PointSinkReceipt(ackedSeq: current) }
        let install = installID.uuidString
        try Self.saveAckRow(installID, acked: ackedThrough, committed: committed, db)
        try store.step(.ackedSeqWritten)
        var receipt = PointSinkReceipt(floorRaised: true)
        let stream = Self.streamKey(.watch(WatchBatchKey(installID: installID, seq: 1)))
        let below = try Int.fetchAll(
            db, sql: "SELECT seq FROM watch_held WHERE install_id = ? AND seq <= ? ORDER BY seq",
            arguments: [install, ackedThrough])
        for seq in below {
            let key = WatchBatchKey(installID: installID, seq: seq)
            if let held = try HeldBatchRows.take(key, db) {
                try write(held, stream: stream, watchInstall: install, endOfStream: true, into: &receipt, db)
                _ = try record(key, nowMs: nowMs, db)
            }
        }
        // Nothing above the old ack was recorded (only a batch that follows on is), so the ack is the floor here.
        var acked = ackedThrough
        while let held = try HeldBatchRows.take(WatchBatchKey(installID: installID, seq: acked + 1), db) {
            try write(held, stream: stream, watchInstall: install, endOfStream: true, into: &receipt, db)
            acked = try record(WatchBatchKey(installID: installID, seq: acked + 1), nowMs: nowMs, db)
        }
        receipt.ackedSeq = acked
        return receipt
    }

    /// Zones, tombstones, points with markers and one pending-upload row each, and the stream's new
    /// filter state; adds its counts to `receipt`.
    private func write(
        _ points: [Point], stream: String, watchInstall: String? = nil, endOfStream: Bool,
        into receipt: inout PointSinkReceipt, _ db: Database
    ) throws {
        let zones = try GRDBZoneStore.circles(db)
        let zoneSet = ZoneSet(circles: zones)
        receipt.droppedInZone += points.count { zoneSet.contains($0) }
        var state = try FilterStateRows.load(stream, db)
        var filtered = store.zoneFilter.filter(points, zones: zones, state: &state)
        if endOfStream { filtered += store.zoneFilter.finish(zones: zones, state: &state) }
        try store.step(.zonesApplied)

        let tombstones = try Tombstone.fetchAll(db)
        let kept = filtered.filter { p in !tombstones.contains { $0.covers(p) } }
        receipt.droppedByTombstone += filtered.count - kept.count
        try store.step(.tombstonesApplied)

        var ids: [Int64] = []
        var markers: [(Int64, PointEvent)] = []
        for p in kept {
            if let id = try PointRows.insert(p, watchInstall: watchInstall, db) {
                ids.append(id)
                if let event = p.event { markers.append((id, event)) }
                if stream == Self.streamKey(.phone), p.source == .phone, !p.synthetic, p.event == nil,
                   receipt.insertedPhoneFix.map({ p.timestamp > $0.timestamp }) ?? true {
                    receipt.insertedPhoneFix = p
                }
            } else {
                receipt.duplicates += 1
            }
        }
        receipt.stored += ids.count
        try store.step(.pointsWritten)

        for (id, event) in markers {
            try db.execute(sql: "INSERT INTO marker (point_id, event) VALUES (?, ?)", arguments: [id, event.rawValue])
        }
        try store.step(.markersWritten)

        for id in ids {
            try db.execute(sql: "INSERT INTO pending_upload (point_id, batch_id) VALUES (?, NULL)", arguments: [id])
        }
        try store.step(.pendingRowsWritten)

        try FilterStateRows.save(state, stream: stream, db)
        try store.step(.filterStateWritten)
    }

    /// Records `(installID, seq)` and returns the new `acked_seq`: the highest `n` such that batches `1...n` are
    /// all recorded or below the watch's floor. `committed_seq` moves over every batch recorded in sequence, and
    /// records at or below it are pruned, since it alone identifies them as committed.
    private func record(_ key: WatchBatchKey, nowMs: Int64, _ db: Database) throws -> Int {
        let install = key.installID.uuidString
        try db.execute(
            sql: "INSERT INTO watch_batch (install_id, seq, committed_ms) VALUES (?, ?, ?)",
            arguments: [install, key.seq, nowMs])
        try store.step(.batchRecorded)
        var (acked, committed) = try Self.ackRow(key.installID, db)
        while try Self.isRecorded(WatchBatchKey(installID: key.installID, seq: committed + 1), db) {
            committed += 1
        }
        acked = max(acked, committed)
        while try Self.isRecorded(WatchBatchKey(installID: key.installID, seq: acked + 1), db) {
            acked += 1
        }
        try Self.saveAckRow(key.installID, acked: acked, committed: committed, db)
        try db.execute(
            sql: "DELETE FROM watch_batch WHERE install_id = ? AND seq <= ?", arguments: [install, committed])
        try store.step(.ackedSeqWritten)
        return acked
    }

    static func ackedSeq(_ installID: UUID, _ db: Database) throws -> Int {
        try ackRow(installID, db).acked
    }

    /// The published `acked_seq` and `committed_seq` (0 and 0 for an install never seen).
    private static func ackRow(_ installID: UUID, _ db: Database) throws -> (acked: Int, committed: Int) {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT acked_seq, committed_seq FROM watch_ack WHERE install_id = ?",
            arguments: [installID.uuidString])
        else { return (0, 0) }
        return (row["acked_seq"], row["committed_seq"])
    }

    private static func saveAckRow(_ installID: UUID, acked: Int, committed: Int, _ db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO watch_ack (install_id, acked_seq, committed_seq) VALUES (?, ?, ?)
                ON CONFLICT (install_id) DO UPDATE SET acked_seq = excluded.acked_seq,
                    committed_seq = excluded.committed_seq
                """,
            arguments: [installID.uuidString, acked, committed])
    }

    private static func isRecorded(_ key: WatchBatchKey, _ db: Database) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM watch_batch WHERE install_id = ? AND seq = ?)",
            arguments: [key.installID.uuidString, key.seq]) ?? false
    }

    /// One `ZoneFilterState` per stream: the phone, each watch install and each import route.
    static func streamKey(_ origin: PointOrigin) -> String {
        switch origin {
        case .phone: "phone"
        case .watch(let key): "watch:\(key.installID.uuidString)"
        case .health(let id): "health:\(id)"
        case .gpx(let id): "gpx:\(id)"
        case .timeline(let id): "timeline:\(id)"
        }
    }
}

/// Watch batches received above a gap, kept unfiltered until the batches below them are committed.
enum HeldBatchRows {
    static func contains(_ key: WatchBatchKey, _ db: Database) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM watch_held WHERE install_id = ? AND seq = ?)",
            arguments: [key.installID.uuidString, key.seq]) ?? false
    }

    static func hold(_ key: WatchBatchKey, points: [Point], nowMs: Int64, _ db: Database) throws {
        try db.execute(
            sql: "INSERT INTO watch_held (install_id, seq, points, received_ms) VALUES (?, ?, ?, ?)",
            arguments: [key.installID.uuidString, key.seq, try JSONEncoder().encode(points), nowMs])
    }

    /// Removes and returns the held batch's points; nil when that batch is not held.
    static func take(_ key: WatchBatchKey, _ db: Database) throws -> [Point]? {
        let args: StatementArguments = [key.installID.uuidString, key.seq]
        guard let data = try Data.fetchOne(
            db, sql: "SELECT points FROM watch_held WHERE install_id = ? AND seq = ?", arguments: args)
        else { return nil }
        try db.execute(sql: "DELETE FROM watch_held WHERE install_id = ? AND seq = ?", arguments: args)
        return try JSONDecoder().decode([Point].self, from: data)
    }
}

/// Persistence of `ZoneFilterState` per stream, written in the commit transaction.
enum FilterStateRows {
    private struct Stored: Codable {
        var previousRaw: Point?
        var previousRawInside: Bool
        var held: Point?
    }

    static func load(_ stream: String, _ db: Database) throws -> ZoneFilterState {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM filter_state WHERE stream = ?", arguments: [stream])
        else { return ZoneFilterState() }
        let s = try JSONDecoder().decode(Stored.self, from: data)
        return ZoneFilterState(previousRaw: s.previousRaw, previousRawInside: s.previousRawInside, held: s.held)
    }

    /// A fresh state (after `finish`) removes the row.
    static func save(_ state: ZoneFilterState, stream: String, _ db: Database) throws {
        if state == ZoneFilterState() {
            try db.execute(sql: "DELETE FROM filter_state WHERE stream = ?", arguments: [stream])
            return
        }
        let data = try JSONEncoder().encode(
            Stored(previousRaw: state.previousRaw, previousRawInside: state.previousRawInside, held: state.held))
        try db.execute(
            sql: """
                INSERT INTO filter_state (stream, state) VALUES (?, ?)
                ON CONFLICT (stream) DO UPDATE SET state = excluded.state
                """,
            arguments: [stream, data])
    }
}
