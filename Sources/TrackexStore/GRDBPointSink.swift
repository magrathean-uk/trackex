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
/// A watch batch above a gap (`seq > acked_seq + 1`) is held without the fixes the zones withhold (a break in their
/// place, `HeldBatch`) and does not move `acked_seq`; the commit that closes the gap writes it, and every held
/// batch that follows on, in sequence order through the stream's one filter state. One whose gap never closes is
/// written with a break in place of the gap (`releaseReplaced`, `releaseOverdue`). So arrival order adds no other
/// break beyond those for dropped fixes; a crossing inside a held batch has no rim points. A batch at or below
/// `acked_seq` is a repeat only when this phone committed it (at or below `committed_seq`, or recorded);
/// otherwise, below a watch floor, it is committed. A repeat adds no point, but a break it now carries is kept
/// (`takeBreaks`).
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
            let released = try self.releaseReplaced(by: origin, nowMs: nowMs, db)
            return try self.commit(points, origin: origin, endOfStream: endOfStream, nowMs: nowMs,
                                   acceptance: acceptance, db).adding(released)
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

    func commit(
        _ points: [Point], origin: PointOrigin, endOfStream: Bool, nowMs: Int64,
        acceptance: HubInputAcceptance? = nil, _ db: Database
    ) throws -> PointSinkReceipt {
        guard case .watch(let key) = origin else {
            var receipt = PointSinkReceipt()
            try store.step(.batchChecked)
            try write(points, stream: importStream(origin, db), endOfStream: endOfStream,
                      inputAcceptance: acceptance, into: &receipt, db)
            return receipt
        }
        guard (1...Contract.maxWatchSeq).contains(key.seq) else { throw StoreError.invalidSequence(key.seq) }
        let (current, committed) = try Self.ackRow(key.installID, db)
        // Only a batch this phone has a record of committing is a repeat (DEC-056 fix): one at or below a floor that
        // this phone never committed goes through the normal filtered path below.
        if try key.seq <= committed || Self.isRecorded(key, db) || HeldBatchRows.contains(key, db) {
            // A held batch's copy is filtered by `HeldBatchRows.takeBreaks`, which also keeps a trailing break.
            let copy = try HeldBatchRows.contains(key, db) ? points : Self.passingDeletedBreaks(points, db)
            let queued = try Self.takeBreaks(of: copy, key: key, db)
            return PointSinkReceipt(ackedSeq: current, repeatedBatch: true, queuedGapCarrier: queued)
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
            // A later batch that arrives first is held, without the fixes the zones withhold, until the gap below it
            // closes, so `ZoneFilter` sees the stream in sequence order whatever the arrival order.
            receipt.queuedGapCarrier = try HeldBatchRows.hold(
                key, received: HeldBatch(points: points, breakAfter: false, endOfStream: endOfStream),
                nowMs: nowMs, acceptance: acceptance, db)
            try store.step(.batchHeld)
            receipt.ackedSeq = current
            return receipt
        }
        try write(points, stream: stream, watchInstall: install, endOfStream: endOfStream,
                  inputAcceptance: acceptance, into: &receipt, db)
        var acked = try record(key, nowMs: nowMs, db)
        // The gap is closed: commit every held batch that now follows on, in sequence order.
        while let held = try HeldBatchRows.take(WatchBatchKey(installID: key.installID, seq: acked + 1), db) {
            try write(held, key: WatchBatchKey(installID: key.installID, seq: acked + 1),
                      endOfStream: held.batch.endOfStream ?? endOfStream, into: &receipt, db)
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
        // A batch released above a gap (`releaseReplaced`) is recorded already, so the ack passes over it.
        var acked = ackedThrough
        while try Self.isRecorded(WatchBatchKey(installID: installID, seq: acked + 1), db) { acked += 1 }
        try Self.saveAckRow(installID, acked: acked, committed: committed, db)
        try store.step(.ackedSeqWritten)
        var receipt = PointSinkReceipt(floorRaised: true)
        let below = try Int.fetchAll(
            db, sql: "SELECT seq FROM watch_held WHERE install_id = ? AND seq <= ? ORDER BY seq",
            arguments: [install, ackedThrough])
        for seq in below {
            let key = WatchBatchKey(installID: installID, seq: seq)
            if let held = try HeldBatchRows.take(key, db) {
                try write(held, key: key, endOfStream: held.batch.endOfStream ?? true, into: &receipt, db)
                _ = try record(key, nowMs: nowMs, db)
            }
        }
        while let held = try HeldBatchRows.take(WatchBatchKey(installID: installID, seq: acked + 1), db) {
            try write(held, key: WatchBatchKey(installID: installID, seq: acked + 1),
                      endOfStream: held.batch.endOfStream ?? true, into: &receipt, db)
            acked = try record(WatchBatchKey(installID: installID, seq: acked + 1), nowMs: nowMs, db)
        }
        receipt.ackedSeq = acked
        return receipt
    }

    // Zones, tombstones, points with markers and pending rows, and the stream filter state.
    // The filtering and admission state commit atomically with the points.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func write(
        _ points: [Point], stream: String, watchInstall: String? = nil, endOfStream: Bool,
        inputAcceptance: HubInputAcceptance? = nil, breakAfterLast: Bool = false,
        into receipt: inout PointSinkReceipt, _ db: Database
    ) throws {
        let checkpoint = try FilterStateRows.checkpoint(stream, db)
        let live = try Self.withoutDeletedFixes(points, db)
        receipt.droppedByTombstone += points.count - live.kept.count
        let late = watchInstall != nil
            && Self.isLate(live.kept.isEmpty ? points : live.kept, watermark: checkpoint.watermark)
        let oldState = checkpoint.state
        let oldAdmissions = checkpoint.admissions
        let filteredInput = admissionBoundaries(
            in: live.kept, acceptance: inputAcceptance,
            previousRaw: oldState.previousRaw, previousRawPosition: oldAdmissions.previousRaw,
            held: oldState.held, heldPosition: oldAdmissions.held)
        let zoned = try zoneFiltered(
            filteredInput, from: checkpoint, endOfStream: endOfStream, acrossDeliveries: watchInstall != nil, db)
        var state = zoned.state
        receipt.droppedInZone += zoned.droppedInZone
        let dated = Self.withoutImpossibleDates(zoned.points, state: &state, late: late)
        receipt.droppedWithoutDate += zoned.points.count - dated.count
        try store.step(.zonesApplied)

        let tombstones = try Tombstone.fetchAll(db)
        let staged = Self.includingPurgedTail(
            dated, watch: watchInstall != nil, state: &state, tombstones: tombstones)
        let undeleted = try Self.tombstoneFiltered(staged, tombstones: tombstones, db)
        let kept = undeleted.kept
        receipt.droppedByTombstone += staged.count - kept.count
        try store.step(.tombstonesApplied)

        var ids: [Int64] = []
        // Only an import's run needs the days.
        var imported: [(id: Int64, day: LocalDay)] = []
        var markers: [(Int64, PointEvent)] = []
        var duplicateBreaks: [Int64] = []
        for p in kept {
            let twin = try watchInstall.flatMap { try PointRows.storedByAnotherInstall(p, watchInstall: $0, db) }
            if twin == nil, let id = try PointRows.insert(p, watchInstall: watchInstall, db) {
                ids.append(id)
                if importRun != nil { imported.append((id: id, day: p.day)) }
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
                if let stored = try Self.breakCarrier(of: p, watchInstall: watchInstall, twin: twin, db) { duplicateBreaks.append(stored) }
            }
        }
        receipt.stored += ids.count
        if let importRun {
            let nowMs = store.clock().storeMilliseconds
            try PhoneStore.record(importRun, points: imported, nowMs: nowMs, db)
        }
        try store.step(.pointsWritten)

        let marker = try db.cachedStatement(sql: "INSERT INTO marker (point_id, event) VALUES (?, ?)")
        for (id, event) in markers { try marker.execute(arguments: [id, event.rawValue]) }
        try store.step(.markersWritten)

        let pending = try db.cachedStatement(sql: "INSERT INTO pending_upload (point_id, batch_id) VALUES (?, NULL)")
        for id in ids { try pending.execute(arguments: [id]) }
        try store.step(.pendingRowsWritten)
        try Self.repairBreaks(
            duplicates: duplicateBreaks, lateEdgesOf: late ? kept : [], watchInstall: watchInstall, state: &state, db)

        try Self.applyAreaGaps(live.areaGaps + undeleted.areaGaps, watchInstall: watchInstall, state: &state, receipt: &receipt, db)
        let latestRawMs = state.previousRaw?.timestamp.storeMilliseconds
        try Self.guardAfterPurge(ids.isEmpty ? [] : kept, install: watchInstall, tombstones: tombstones, state: &state, db)
        let deletedBreak = Self.owedPastHeld(undeleted.breakAfter, late: late, state: &state)
        // A break owed after the last fix: one the zones or a delete removed from the end of the batch.
        if live.breakAfter || deletedBreak || breakAfterLast || zoned.lateBreakOwed {
            if late, let watchInstall, let last = points.last {
                try Self.breakFollower(of: last.timestamp, watchInstall: watchInstall, state: &state, db)
            } else {
                state.previousRawInside = true
            }
        }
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
            state, stream: stream, admissions: .init(previousRaw: previousPosition, held: heldPosition),
            marks: [checkpoint.watermark, latestRawMs], db)
        try store.step(.filterStateWritten)
    }

    /// Run once a delivery's pending rows exist: `markBreak` on a fix it just inserted then updates that row instead of
    /// adding a second one, which aborted the whole delivery (round 3 medium 1). A duplicate's break is forwarded here
    /// too, so a withdrawn copy passes it to a fix later in the same delivery whatever the wire order (round 4
    /// medium 1).
    private static func repairBreaks(
        duplicates: [Int64], lateEdgesOf late: [Point], watchInstall: String?, state: inout ZoneFilterState,
        _ db: Database
    ) throws {
        for id in duplicates {
            if let owed = try PhoneStore.markBreak(id, db) { oweInDelivery(after: owed, state: &state) }
        }
        if !late.isEmpty { try breakLateEdges(late, watchInstall: watchInstall, db) }
    }

    /// The stored row a duplicate's break goes onto, when the copy carries one: the stored row keeps its key, and a
    /// break this copy carries (a zone or rim key collision passed it here) goes onto that row and its upload, or the
    /// route would join across the gap (round 2 review). Applied once the delivery's rows are staged (round 4
    /// medium 1).
    static func breakCarrier(of p: Point, watchInstall: String?, twin: Int64?, _ db: Database) throws -> Int64? {
        guard p.breakBefore else { return nil }
        return try twin ?? Int64.fetchOne(
            db, sql: "SELECT id FROM point WHERE t_ms = ? AND source = ? AND (source != 'watch' OR watch_install IS ?)",
            arguments: [p.timestamp.storeMilliseconds, p.source.rawValue, watchInstall])
    }
}

extension GRDBPointSink {
    /// Records `(installID, seq)` and returns the new `acked_seq`: the highest `n` such that batches `1...n` are
    /// all recorded or below the watch's floor. `committed_seq` moves over every batch recorded in sequence, and
    /// records at or below it are pruned, since it alone identifies them as committed.
    func record(_ key: WatchBatchKey, nowMs: Int64, _ db: Database) throws -> Int {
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

    static func isRecorded(_ key: WatchBatchKey, _ db: Database) throws -> Bool {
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
