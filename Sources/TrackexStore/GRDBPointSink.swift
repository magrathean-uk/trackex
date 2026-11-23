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
/// never adds rim points or breaks.
public struct GRDBPointSink: PointSink {
    let store: PhoneStore
    /// The import run the points this sink stores belong to; nil for tracking and plain commits.
    let importRun: ImportRunTag?

    public init(store: PhoneStore) {
        self.store = store
        importRun = nil
    }

    init(store: PhoneStore, importRun: ImportRunTag?) {
        self.store = store
        self.importRun = importRun
    }

    /// The newest import runs, newest first (`PhoneStore.importRuns`).
    public func importRuns(limit: Int) async throws -> [ImportRun] {
        try await store.importRuns(limit: limit)
    }

    /// Undoes one import run (`PhoneStore.undoImport`); the points removed locally.
    @discardableResult
    public func undoImport(_ id: Int64) async throws -> Int {
        try await store.undoImport(id)
    }

    /// A sink for one new import (a GPX file or a Health run) of `source`: every point it stores is
    /// recorded under one import run, created by the first commit that stores a point, so the run can
    /// be listed and undone as a whole (IMP-12).
    public func importing(_ source: PointSource, title: String) -> GRDBPointSink {
        GRDBPointSink(store: store, importRun: ImportRunTag(token: UUID().uuidString, source: source, title: title))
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
        guard case .watch(let key) = origin else {
            var receipt = PointSinkReceipt()
            try store.step(.batchChecked)
            try write(points, stream: Self.streamKey(origin), endOfStream: endOfStream, into: &receipt, db)
            return receipt
        }
        guard key.seq >= 1 else { throw StoreError.invalidSequence(key.seq) }
        let current = try Self.ackedSeq(key.installID, db)
        if try key.seq <= current || Self.isRecorded(key, db) || HeldBatchRows.contains(key, db) {
            return PointSinkReceipt(ackedSeq: current, repeatedBatch: true)
        }
        try store.step(.batchChecked)
        guard key.seq == current + 1 else {
            // A later batch that arrives first is held, unfiltered, until the gap below it closes, so
            // `ZoneFilter` sees the stream in sequence order whatever the arrival order.
            try HeldBatchRows.hold(key, points: points, nowMs: nowMs, db)
            try store.step(.batchHeld)
            return PointSinkReceipt(ackedSeq: current)
        }
        var receipt = PointSinkReceipt()
        let stream = Self.streamKey(origin)
        try write(points, stream: stream, endOfStream: endOfStream, into: &receipt, db)
        var acked = try record(key, nowMs: nowMs, db)
        // The gap is closed: commit every held batch that now follows on, in sequence order.
        while let held = try HeldBatchRows.take(WatchBatchKey(installID: key.installID, seq: acked + 1), db) {
            try write(held, stream: stream, endOfStream: endOfStream, into: &receipt, db)
            acked = try record(WatchBatchKey(installID: key.installID, seq: acked + 1), nowMs: nowMs, db)
        }
        receipt.ackedSeq = acked
        return receipt
    }

    /// Zones, tombstones, points with markers and one pending-upload row each, and the stream's new
    /// filter state; adds its counts to `receipt`.
    private func write(
        _ points: [Point], stream: String, endOfStream: Bool, into receipt: inout PointSinkReceipt, _ db: Database
    ) throws {
        let (filtered, state) = try zoneFiltered(points, stream: stream, endOfStream: endOfStream, db)
        receipt.droppedInZone += filtered.droppedInZone
        try store.step(.zonesApplied)

        let kept = try Self.tombstoneFiltered(filtered.points, db)
        receipt.droppedByTombstone += filtered.points.count - kept.count
        try store.step(.tombstonesApplied)

        var ids: [Int64] = []
        var days: [LocalDay] = []
        var markers: [(Int64, PointEvent)] = []
        for p in kept {
            if let id = try PointRows.insert(p, db) {
                ids.append(id)
                days.append(p.day)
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
        if let importRun {
            let nowMs = store.clock().storeMilliseconds
            try PhoneStore.record(importRun, points: zip(ids, days).map { (id: $0, day: $1) }, nowMs: nowMs, db)
        }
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

    /// The stream's points through the stored zones with its persisted filter state: what is left, how
    /// many raw points lay inside a zone, and the stream's new filter state. Reads only.
    private func zoneFiltered(
        _ points: [Point], stream: String, endOfStream: Bool, _ db: Database
    ) throws -> ((points: [Point], droppedInZone: Int), ZoneFilterState) {
        let zones = try GRDBZoneStore.circles(db)
        let zoneSet = ZoneSet(circles: zones)
        let inside = points.count { zoneSet.contains($0) }
        var state = try FilterStateRows.load(stream, db)
        var filtered = store.zoneFilter.filter(points, zones: zones, state: &state)
        if endOfStream { filtered += store.zoneFilter.finish(zones: zones, state: &state) }
        return ((filtered, inside), state)
    }

    /// The points no tombstone covers and whose key no import undo removed. Reads only.
    private static func tombstoneFiltered(_ points: [Point], _ db: Database) throws -> [Point] {
        let tombstones = try Tombstone.fetchAll(db)
        let undone = try db.cachedStatement(sql: "SELECT EXISTS (SELECT 1 FROM undone_key WHERE t_ms = ? AND source = ?)")
        return try points.filter { p in
            guard !tombstones.contains(where: { $0.covers(p) }) else { return false }
            let key = StoredPointKey(p)
            return try !(Bool.fetchOne(undone, arguments: [key.milliseconds, key.source.rawValue]) ?? false)
        }
    }

    // MARK: Import preview

    /// What committing `points` as one whole stream (`endOfStream`) under `origin` would do now, after the
    /// keys in `seen` (the earlier routes of the same preview) had been stored. It runs the commit's own
    /// zone, tombstone and duplicate rules in a read transaction and writes nothing: no point, filter state
    /// or pending row. The result's `keys` are the idempotency keys the commit would store, for the caller
    /// to add to `seen` before the next route.
    public func preview(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool = true, excluding seen: Set<StoredPointKey> = []
    ) async throws -> CommitPreview {
        let stream = Self.streamKey(origin)
        return try await store.writer.read { db in
            let (filtered, _) = try self.zoneFiltered(points, stream: stream, endOfStream: endOfStream, db)
            let kept = try Self.tombstoneFiltered(filtered.points, db)
            var result = CommitPreview()
            result.receipt.droppedInZone = filtered.droppedInZone
            result.receipt.droppedByTombstone = filtered.points.count - kept.count
            var added: Set<StoredPointKey> = []
            let statement = try db.cachedStatement(sql: "SELECT EXISTS (SELECT 1 FROM point WHERE t_ms = ? AND source = ?)")
            for p in kept {
                let key = StoredPointKey(p)
                let stored = try Bool.fetchOne(statement, arguments: [key.milliseconds, key.source.rawValue]) ?? false
                if stored || seen.contains(key) || !added.insert(key).inserted {
                    result.receipt.duplicates += 1
                } else {
                    result.keys.append(key)
                }
            }
            result.receipt.stored = result.keys.count
            return result
        }
    }

    /// The zones and deletions a commit applies, as they stand now. An import preview captures it before
    /// its dry run; the import's commit compares it with the current one, so a zone edited, a day or area
    /// deleted or an import undone since the preview is never committed under counts the owner did not see.
    /// It is a persisted counter that every such write raises, so an edit that is later reverted still
    /// counts as a change.
    public func rulesRevision() async throws -> StoreRulesRevision {
        try await store.writer.read { db in
            StoreRulesRevision(value: try Int64.fetchOne(db, sql: "SELECT value FROM rules_revision WHERE id = 1") ?? 0)
        }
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

/// A stored point's idempotency key on the phone: (timestamp in milliseconds, source).
public struct StoredPointKey: Sendable, Hashable {
    public var milliseconds: Int64
    public var source: PointSource

    public init(_ point: Point) {
        milliseconds = point.timestamp.storeMilliseconds
        source = point.source
    }
}

/// What one commit would do, from `GRDBPointSink.preview`: its receipt (`stored` counts the points it
/// would add) and the keys of those points.
public struct CommitPreview: Sendable, Hashable {
    public var receipt = PointSinkReceipt()
    public var keys: [StoredPointKey] = []

    public init() {}
}

/// The zones and deletions in force, from `GRDBPointSink.rulesRevision`: equal values mean no zone, deletion
/// or import undo was written in between (the store raises the counter on each, in the same transaction).
public struct StoreRulesRevision: Sendable, Hashable {
    let value: Int64
}
