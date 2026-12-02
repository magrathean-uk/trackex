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
/// A watch batch above a gap (`seq > acked_seq + 1`) is held without its fixes inside a zone (a break in their
/// place, `HeldBatch`) and does not move `acked_seq`; the commit that closes the gap writes it, and every held
/// batch that follows on, in sequence order through the stream's one filter state. So arrival order adds no
/// break beyond those for dropped fixes; a crossing inside a held batch has no rim points. A batch at or below
/// `acked_seq` is a repeat only when this phone committed it (at or below `committed_seq`, or recorded);
/// otherwise, below a watch floor, it is committed.
public struct GRDBPointSink: PointSink {
    let store: PhoneStore
    let managedInputAcceptance: @Sendable () async -> HubInputAcceptance?
    /// The import run the points this sink stores belong to; nil for tracking and plain commits.
    let importRun: ImportRunTag?

    public init(store: PhoneStore) {
        self.store = store
        importRun = nil
        managedInputAcceptance = { nil }
    }

    init(
        store: PhoneStore, importRun: ImportRunTag? = nil,
        managedInputAcceptance: @escaping @Sendable () async -> HubInputAcceptance? = { nil }
    ) {
        self.store = store
        self.importRun = importRun
        self.managedInputAcceptance = managedInputAcceptance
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
        GRDBPointSink(
            store: store, importRun: ImportRunTag(token: UUID().uuidString, source: source, title: title),
            managedInputAcceptance: managedInputAcceptance)
    }

    public func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        let nowMs = store.clock().storeMilliseconds
        let acceptance = points.isEmpty ? nil : await managedInputAcceptance()
        return try await store.writer.write { db in
            try self.commit(points, origin: origin, endOfStream: endOfStream, nowMs: nowMs,
                            acceptance: acceptance, db)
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

    fileprivate func commit(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool, nowMs: Int64,
        acceptance: HubInputAcceptance? = nil, _ db: Database
    ) throws -> PointSinkReceipt {
        guard case .watch(let key) = origin else {
            var receipt = PointSinkReceipt()
            try store.step(.batchChecked)
            try write(points, stream: Self.streamKey(origin), endOfStream: endOfStream,
                      inputAcceptance: acceptance, into: &receipt, db)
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
            try write(points, stream: stream, watchInstall: install, endOfStream: endOfStream,
                      inputAcceptance: acceptance, into: &receipt, db)
            receipt.ackedSeq = try record(key, nowMs: nowMs, db)
            return receipt
        }
        guard key.seq == current + 1 else {
            // A later batch that arrives first is held, without its fixes inside a zone, until the gap below it
            // closes, so `ZoneFilter` sees the stream in sequence order whatever the arrival order.
            try HeldBatchRows.hold(key, points: points, nowMs: nowMs, acceptance: acceptance, db)
            try store.step(.batchHeld)
            return PointSinkReceipt(ackedSeq: current)
        }
        try write(points, stream: stream, watchInstall: install, endOfStream: endOfStream,
                  inputAcceptance: acceptance, into: &receipt, db)
        var acked = try record(key, nowMs: nowMs, db)
        // The gap is closed: commit every held batch that now follows on, in sequence order.
        while let held = try HeldBatchRows.take(WatchBatchKey(installID: key.installID, seq: acked + 1), db) {
            try write(held.batch.points, stream: stream, watchInstall: install, endOfStream: endOfStream,
                      inputAcceptance: held.acceptance, into: &receipt, db)
            if held.batch.breakAfter { try FilterStateRows.oweBreak(stream, db) }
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
                try write(held.batch.points, stream: stream, watchInstall: install, endOfStream: true,
                          inputAcceptance: held.acceptance, into: &receipt, db)
                if held.batch.breakAfter { try FilterStateRows.oweBreak(stream, db) }
                _ = try record(key, nowMs: nowMs, db)
            }
        }
        // Nothing above the old ack was recorded (only a batch that follows on is), so the ack is the floor here.
        var acked = ackedThrough
        while let held = try HeldBatchRows.take(WatchBatchKey(installID: installID, seq: acked + 1), db) {
            try write(held.batch.points, stream: stream, watchInstall: install, endOfStream: true,
                      inputAcceptance: held.acceptance, into: &receipt, db)
            if held.batch.breakAfter { try FilterStateRows.oweBreak(stream, db) }
            acked = try record(WatchBatchKey(installID: installID, seq: acked + 1), nowMs: nowMs, db)
        }
        receipt.ackedSeq = acked
        return receipt
    }

    /// Zones, tombstones, points with markers and one pending-upload row each, and the stream's new
    /// filter state; adds its counts to `receipt`.
    private func write(
        _ points: [Point], stream: String, watchInstall: String? = nil, endOfStream: Bool,
        inputAcceptance: HubInputAcceptance? = nil,
        into receipt: inout PointSinkReceipt, _ db: Database
    ) throws {
        let late = try watchInstall != nil && Self.isLate(points, stream: stream, db)
        let oldState = try FilterStateRows.load(stream, db)
        let oldAdmissions = try FilterStateRows.admissions(stream, db)
        let filteredInput = admissionBoundaries(
            in: points, acceptance: inputAcceptance,
            previousRaw: oldState.previousRaw, previousRawPosition: oldAdmissions.previousRaw,
            held: oldState.held, heldPosition: oldAdmissions.held)
        let (filtered, zoneState) = try zoneFiltered(
            filteredInput, stream: stream, endOfStream: endOfStream, acrossDeliveries: watchInstall != nil, db)
        var state = zoneState
        receipt.droppedInZone += filtered.droppedInZone
        try store.step(.zonesApplied)

        let (kept, areaGaps) = try Self.tombstoneFiltered(filtered.points, db)
        receipt.droppedByTombstone += filtered.points.count - kept.count
        try store.step(.tombstonesApplied)

        var ids: [Int64] = []
        var days: [LocalDay] = []
        var markers: [(Int64, PointEvent)] = []
        var duplicateBreaks: [Int64] = []
        for p in kept {
            if let id = try PointRows.insert(p, watchInstall: watchInstall, db) {
                ids.append(id)
                days.append(p.day)
                let position: HubRecoveryPosition?
                if sameStoredFix(p, oldState.held), oldState.held != nil {
                    position = oldAdmissions.held
                } else {
                    position = admittedPosition(for: p, acceptance: inputAcceptance)
                }
                try ManagedInputRows.record(id, position: position, db)
                if let event = p.event { markers.append((id, event)) }
                if stream == Self.streamKey(.phone), p.source == .phone, !p.synthetic, p.event == nil,
                   receipt.insertedPhoneFix.map({ p.timestamp > $0.timestamp }) ?? true {
                    receipt.insertedPhoneFix = p
                }
            } else {
                receipt.duplicates += 1
                if let stored = try Self.breakCarrier(of: p, watchInstall: watchInstall, db) { duplicateBreaks.append(stored) }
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
        try Self.repairBreaks(duplicates: duplicateBreaks, lateEdgesOf: late ? kept : [], watchInstall: watchInstall, db)

        try Self.applyAreaGaps(areaGaps, watchInstall: watchInstall, state: &state, receipt: &receipt, db)
        let previousPosition: HubRecoveryPosition?
        let heldPosition: HubRecoveryPosition?
        if sameStoredFix(state.previousRaw, oldState.previousRaw) {
            previousPosition = oldAdmissions.previousRaw
        } else {
            previousPosition = state.previousRaw.flatMap { admittedPosition(for: $0, acceptance: inputAcceptance) }
        }
        if sameStoredFix(state.held, oldState.held) {
            heldPosition = oldAdmissions.held
        } else {
            heldPosition = state.held.flatMap { admittedPosition(for: $0, acceptance: inputAcceptance) }
        }
        try FilterStateRows.save(
            state, stream: stream, admissions: .init(previousRaw: previousPosition, held: heldPosition), db)
        try store.step(.filterStateWritten)
    }

    /// Run once a delivery's pending rows exist: `markBreak` on a fix it just inserted then updates that row instead of
    /// adding a second one, which aborted the whole delivery (round 3 medium 1). A duplicate's break is forwarded here
    /// too, so a withdrawn copy passes it to a fix later in the same delivery whatever the wire order (round 4
    /// medium 1).
    private static func repairBreaks(duplicates: [Int64], lateEdgesOf late: [Point], watchInstall: String?, _ db: Database) throws {
        for id in duplicates { try PhoneStore.markBreak(id, db) }
        if !late.isEmpty { try breakLateEdges(late, watchInstall: watchInstall, db) }
    }

    /// The stored row a duplicate's break goes onto, when the copy carries one: the stored row keeps its key, and a
    /// break this copy carries (a zone or rim key collision passed it here) goes onto that row and its upload, or the
    /// route would join across the gap (round 2 review). Applied once the delivery's rows are staged (round 4
    /// medium 1).
    private static func breakCarrier(of p: Point, watchInstall: String?, _ db: Database) throws -> Int64? {
        guard p.breakBefore else { return nil }
        return try Int64.fetchOne(
            db, sql: "SELECT id FROM point WHERE t_ms = ? AND source = ? AND (source != 'watch' OR watch_install IS ?)",
            arguments: [p.timestamp.storeMilliseconds, p.source.rawValue, watchInstall])
    }

    private enum AdmissionLineage: Equatable {
        case legacy
        case managed(identity: String, generation: UInt64)

        init(_ position: HubRecoveryPosition?) {
            if let position { self = .managed(identity: position.identity, generation: position.generation) }
            else { self = .legacy }
        }
    }

    private func admittedPosition(for point: Point, acceptance: HubInputAcceptance?) -> HubRecoveryPosition? {
        guard let acceptance else { return nil }
        if importRun == nil, let cutoff = acceptance.recordedAtOrAfter, point.timestamp < cutoff { return nil }
        return acceptance.position
    }

    /// Separates unproved, pre-cutoff and newly admitted input before zone filtering can synthesize an edge.
    private func admissionBoundaries(
        in points: [Point], acceptance: HubInputAcceptance?,
        previousRaw: Point?, previousRawPosition: HubRecoveryPosition?,
        held: Point?, heldPosition: HubRecoveryPosition?
    ) -> [Point] {
        var lineage: AdmissionLineage?
        var conflictingStoredState = false
        if previousRaw != nil {
            lineage = AdmissionLineage(previousRawPosition)
        }
        if held != nil {
            let heldLineage = AdmissionLineage(heldPosition)
            if let lineage, lineage != heldLineage { conflictingStoredState = true }
            else { lineage = heldLineage }
        }

        var result: [Point] = []
        result.reserveCapacity(points.count)
        for var point in points {
            let nextLineage = AdmissionLineage(admittedPosition(for: point, acceptance: acceptance))
            if conflictingStoredState || (lineage != nil && lineage != nextLineage) {
                point.breakBefore = true
            }
            result.append(point)
            lineage = nextLineage
            conflictingStoredState = false
        }
        return result
    }

    private func sameStoredFix(_ left: Point?, _ right: Point?) -> Bool {
        guard let left, let right else { return false }
        return left.timestamp.storeMilliseconds == right.timestamp.storeMilliseconds && left.source == right.source
    }

}

extension GRDBPointSink {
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
        let watchInstall: String?
        if case .watch(let batch) = origin { watchInstall = batch.installID.uuidString } else { watchInstall = nil }
        return try await store.writer.read { db in
            let (filtered, _) = try self.zoneFiltered(
                points, stream: stream, endOfStream: endOfStream, acrossDeliveries: watchInstall != nil, db)
            let kept = try Self.tombstoneFiltered(filtered.points, db).kept
            var result = CommitPreview()
            result.receipt.droppedInZone = filtered.droppedInZone
            result.receipt.droppedByTombstone = filtered.points.count - kept.count
            var added: Set<StoredPointKey> = []
            let statement = try db.cachedStatement(sql: """
                SELECT EXISTS (
                    SELECT 1 FROM point WHERE t_ms = ? AND source = ? AND (source != 'watch' OR watch_install IS ?))
                """)
            for p in kept {
                let key = StoredPointKey(p, watchInstall: watchInstall)
                let stored = try Bool.fetchOne(statement, arguments: [key.milliseconds, key.source.rawValue, key.watchInstall]) ?? false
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
        try await store.writer.read { db in try Self.rulesRevision(db) }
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

/// A stored point's idempotency key on the phone, including a known Watch install.
public struct StoredPointKey: Sendable, Hashable {
    public var milliseconds: Int64
    public var source: PointSource
    public var watchInstall: String?

    public init(_ point: Point, watchInstall: String? = nil) {
        milliseconds = point.timestamp.storeMilliseconds
        source = point.source
        self.watchInstall = point.source == .watch ? watchInstall : nil
    }
}

/// What one commit would do, from `GRDBPointSink.preview`: its receipt (`stored` counts the points it
/// would add) and the keys of those points.
public struct CommitPreview: Sendable, Hashable {
    public var receipt = PointSinkReceipt()
    public var keys: [StoredPointKey] = []

    public init() {}
}

extension GRDBPointSink {
    /// `commit`, bound to the zones and deletions an import preview was worked out under: the revision is read in
    /// the same write transaction, before anything is written, and when it differs from `rules` nothing is written
    /// and `StoreError.rulesChanged` is thrown. A zone edit or deletion queued at any point before the commit is
    /// therefore never stored or uploaded past the preview.
    public func commit(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool, rules: StoreRulesRevision
    ) async throws -> PointSinkReceipt {
        let nowMs = store.clock().storeMilliseconds
        let acceptance = points.isEmpty ? nil : await managedInputAcceptance()
        return try await store.writer.write { db in
            guard try Self.rulesRevision(db) == rules else { throw StoreError.rulesChanged }
            return try self.commit(
                points, origin: origin, endOfStream: endOfStream, nowMs: nowMs, acceptance: acceptance, db)
        }
    }

    static func rulesRevision(_ db: Database) throws -> StoreRulesRevision {
        StoreRulesRevision(value: try Int64.fetchOne(db, sql: "SELECT value FROM rules_revision WHERE id = 1") ?? 0)
    }
}

/// The zones and deletions in force, from `GRDBPointSink.rulesRevision`: equal values mean no zone, deletion
/// or import undo was written in between (the store raises the counter on each, in the same transaction).
public struct StoreRulesRevision: Sendable, Hashable {
    let value: Int64
}
