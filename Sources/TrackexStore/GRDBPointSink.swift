import Foundation
import GRDB
import TrackexCore

/// The `PointSink` implementation over `PhoneStore` (interfaces 7 and 8, docs/api/swift-seams.md).
///
/// One `commit` is one write transaction: repeated-batch check, zones through `ZoneFiltering` with
/// the stream's persisted `ZoneFilterState`, tombstones, points with markers and one pending-upload
/// row each, the new filter state and, for a watch batch, the `(install_id, seq)` record and the
/// new contiguous `acked_seq`. A throw anywhere rolls all of it back.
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

    // MARK: Transaction body

    private func commit(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool, nowMs: Int64, _ db: Database
    ) throws -> PointSinkReceipt {
        var receipt = PointSinkReceipt()
        var watchKey: WatchBatchKey?
        if case .watch(let key) = origin {
            guard key.seq >= 1 else { throw StoreError.invalidSequence(key.seq) }
            let current = try Self.ackedSeq(key.installID, db)
            if try key.seq <= current || Self.isRecorded(key, db) {
                return PointSinkReceipt(ackedSeq: current, repeatedBatch: true)
            }
            watchKey = key
        }
        try store.step(.batchChecked)

        let zones = try GRDBZoneStore.circles(db)
        let zoneSet = ZoneSet(circles: zones)
        receipt.droppedInZone = points.count { zoneSet.contains($0) }
        let stream = Self.streamKey(origin)
        var state = try FilterStateRows.load(stream, db)
        var filtered = store.zoneFilter.filter(points, zones: zones, state: &state)
        if endOfStream { filtered += store.zoneFilter.finish(zones: zones, state: &state) }
        try store.step(.zonesApplied)

        let tombstones = try Tombstone.fetchAll(db)
        let kept = filtered.filter { p in !tombstones.contains { $0.covers(p) } }
        receipt.droppedByTombstone = filtered.count - kept.count
        try store.step(.tombstonesApplied)

        var ids: [Int64] = []
        var markers: [(Int64, PointEvent)] = []
        for p in kept {
            if let id = try PointRows.insert(p, db) {
                ids.append(id)
                if let event = p.event { markers.append((id, event)) }
            } else {
                receipt.duplicates += 1
            }
        }
        receipt.stored = ids.count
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

        if let key = watchKey {
            receipt.ackedSeq = try record(key, nowMs: nowMs, db)
        }
        return receipt
    }

    /// Records `(installID, seq)` and returns the new `acked_seq`: the highest `n` such that batches
    /// `1...n` are all recorded.
    private func record(_ key: WatchBatchKey, nowMs: Int64, _ db: Database) throws -> Int {
        let install = key.installID.uuidString
        try db.execute(
            sql: "INSERT INTO watch_batch (install_id, seq, committed_ms) VALUES (?, ?, ?)",
            arguments: [install, key.seq, nowMs])
        try store.step(.batchRecorded)
        var acked = try Self.ackedSeq(key.installID, db)
        while try Self.isRecorded(WatchBatchKey(installID: key.installID, seq: acked + 1), db) {
            acked += 1
        }
        try db.execute(
            sql: """
                INSERT INTO watch_ack (install_id, acked_seq) VALUES (?, ?)
                ON CONFLICT (install_id) DO UPDATE SET acked_seq = excluded.acked_seq
                """,
            arguments: [install, acked])
        try db.execute(
            sql: "DELETE FROM watch_batch WHERE install_id = ? AND seq <= ?", arguments: [install, acked])
        try store.step(.ackedSeqWritten)
        return acked
    }

    static func ackedSeq(_ installID: UUID, _ db: Database) throws -> Int {
        try Int.fetchOne(
            db, sql: "SELECT acked_seq FROM watch_ack WHERE install_id = ?", arguments: [installID.uuidString]) ?? 0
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
