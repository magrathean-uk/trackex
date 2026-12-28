import Foundation
import GRDB
import TrackexCore

/// A watch batch held above a gap: its points, and whether a fix inside a zone was dropped after the last of them.
struct HeldBatch: Codable, Equatable {
    var points: [Point]
    var breakAfter: Bool
    /// The batch's own end-of-stream flag; nil in rows an older build wrote, which take the flag of the commit
    /// that releases them.
    var endOfStream: Bool?

    init(points: [Point], breakAfter: Bool, endOfStream: Bool? = nil) {
        self.points = points
        self.breakAfter = breakAfter
        self.endOfStream = endOfStream
    }

    private enum CodingKeys: String, CodingKey {
        case points, breakAfter = "break_after", endOfStream = "end_of_stream"
    }

    /// The batch with every fix inside `zones` removed: the next fix kept carries `breakBefore` in its place, and
    /// one dropped at the end sets `breakAfter`, so no route is joined across the gap and no position is kept.
    func withoutInterior(_ zones: ZoneSet) -> HeldBatch {
        guard !zones.isEmpty else { return self }
        var kept: [Point] = []
        var owed = false
        for var p in points {
            if zones.contains(p) {
                owed = true
                continue
            }
            if owed { p.breakBefore = true }
            owed = false
            kept.append(p)
        }
        return HeldBatch(points: kept, breakAfter: breakAfter || owed, endOfStream: endOfStream)
    }

    /// The batch without the points `tombstones` cover. A break one of them carried passes to the next point.
    func without(coveredBy tombstones: [Tombstone]) -> HeldBatch {
        var kept: [Point] = []
        var owed = false
        for var p in points {
            if tombstones.contains(where: { $0.covers(p) }) {
                owed = owed || p.breakBefore
                continue
            }
            if owed { p.breakBefore = true }
            owed = false
            kept.append(p)
        }
        return HeldBatch(points: kept, breakAfter: breakAfter || owed, endOfStream: endOfStream)
    }

    /// This batch with every break `copy`, a later copy of it, carries. A break on a point this one no longer holds
    /// passes to the next one it does.
    func withBreaks(of copy: HeldBatch) -> HeldBatch {
        var batch = self
        let places = Dictionary(points.enumerated().map { ($1.timestamp.storeMilliseconds, $0) }, uniquingKeysWith: { first, _ in first })
        var owed = false
        for p in copy.points {
            owed = owed || p.breakBefore
            guard owed, let place = places[p.timestamp.storeMilliseconds] else { continue }
            batch.points[place].breakBefore = true
            owed = false
        }
        batch.breakAfter = breakAfter || copy.breakAfter || owed
        return batch
    }

    /// Stored as the plain point array an older build wrote when there is no trailing break and no flag.
    func encoded() throws -> Data {
        breakAfter || endOfStream != nil ? try JSONEncoder().encode(self) : try JSONEncoder().encode(points)
    }

    static func decoded(_ data: Data) throws -> HeldBatch {
        if let points = try? JSONDecoder().decode([Point].self, from: data) { return HeldBatch(points: points, breakAfter: false) }
        return try JSONDecoder().decode(HeldBatch.self, from: data)
    }
}

/// Watch batches received above a gap, kept until the batches below them are committed. Fixes inside a zone are
/// removed before a batch is held (round 2 review), and again from every held batch at open and on zone changes.
enum HeldBatchRows {
    static func contains(_ key: WatchBatchKey, _ db: Database) throws -> Bool {
        try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM watch_held WHERE install_id = ? AND seq = ?)",
            arguments: [key.installID.uuidString, key.seq]) ?? false
    }

    static func hold(
        _ key: WatchBatchKey, received: HeldBatch, nowMs: Int64, acceptance: HubInputAcceptance?, _ db: Database
    ) throws -> Bool {
        let zones = ZoneSet(circles: try GRDBZoneStore.circles(db))
        var batch = received.withoutInterior(zones)
        let filtered = try GRDBPointSink.tombstoneFiltered(batch.points, tombstones: Tombstone.fetchAll(db), db)
        batch.points = filtered.kept
        var queuedCarrier = false
        for gap in filtered.areaGaps {
            let queued = try WatchPrivacyGapRows.record(
                install: key.installID.uuidString, after: gap.timestamp.storeMilliseconds, db)
            queuedCarrier = queuedCarrier || queued
        }
        try db.execute(
            sql: """
                INSERT INTO watch_held (
                    install_id, seq, points, received_ms, recovery_identity, recovery_generation,
                    recovery_revision, recorded_after_ms
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
            arguments: [
                key.installID.uuidString, key.seq, try batch.encoded(), nowMs,
                acceptance?.position.identity, acceptance.map { Int64($0.position.generation) },
                acceptance.map { Int64($0.position.revision) },
                acceptance?.recordedAtOrAfter.map { $0.storeMilliseconds }
            ])
        return queuedCarrier
    }

    /// Keeps the breaks `received`, a later copy of a held batch, carries; nothing else of it. The copy goes through
    /// the zones and deletions first, as the held one did.
    static func takeBreaks(of received: HeldBatch, key: WatchBatchKey, _ db: Database) throws {
        let args: StatementArguments = [key.installID.uuidString, key.seq]
        guard let data = try Data.fetchOne(
            db, sql: "SELECT points FROM watch_held WHERE install_id = ? AND seq = ?", arguments: args)
        else { return }
        let stored = try HeldBatch.decoded(data)
        let copy = received.withoutInterior(ZoneSet(circles: try GRDBZoneStore.circles(db)))
            .without(coveredBy: try Tombstone.fetchAll(db))
        let batch = stored.withBreaks(of: copy)
        guard batch != stored else { return }
        try db.execute(
            sql: "UPDATE watch_held SET points = ? WHERE install_id = ? AND seq = ?", arguments: [try batch.encoded()] + args)
    }

    /// Removes and returns the held batch; nil when that batch is not held.
    static func take(_ key: WatchBatchKey, _ db: Database) throws -> (batch: HeldBatch, acceptance: HubInputAcceptance?)? {
        let args: StatementArguments = [key.installID.uuidString, key.seq]
        guard let row = try Row.fetchOne(
            db, sql: """
                SELECT points, recovery_identity, recovery_generation, recovery_revision, recorded_after_ms
                FROM watch_held WHERE install_id = ? AND seq = ?
                """, arguments: args)
        else { return nil }
        try db.execute(sql: "DELETE FROM watch_held WHERE install_id = ? AND seq = ?", arguments: args)
        let identity: String? = row["recovery_identity"]
        let generation: Int64? = row["recovery_generation"]
        let revision: Int64? = row["recovery_revision"]
        let acceptance: HubInputAcceptance?
        if let identity, let generation, let revision {
            let cutoffMs: Int64? = row["recorded_after_ms"]
            acceptance = HubInputAcceptance(
                position: HubRecoveryPosition(identity: identity, generation: UInt64(generation), revision: UInt64(revision)),
                recordedAtOrAfter: cutoffMs.map { Date(storeMilliseconds: $0) })
        } else {
            acceptance = nil
        }
        return (try HeldBatch.decoded(row["points"]), acceptance)
    }

    /// Removes the fixes inside the current zones and `areas` from every held batch.
    static func dropInterior(areas: [ZoneCircle] = [], _ db: Database) throws {
        let zones = ZoneSet(circles: try GRDBZoneStore.circles(db) + areas)
        guard !zones.isEmpty else { return }
        try rewrite(db) { $0.withoutInterior(zones) }
    }

    /// Removes the points day deletes cover from every held batch.
    static func dropCovered(by tombstones: [Tombstone], _ db: Database) throws {
        guard !tombstones.isEmpty else { return }
        try rewrite(db) { $0.without(coveredBy: tombstones) }
    }

    private static func rewrite(_ db: Database, _ clean: (HeldBatch) -> HeldBatch) throws {
        let rows = try Row.fetchAll(db, sql: "SELECT install_id, seq, points FROM watch_held")
        for row in rows {
            let stored = try HeldBatch.decoded(row["points"])
            let batch = clean(stored)
            guard batch != stored else { continue }
            try db.execute(
                sql: "UPDATE watch_held SET points = ? WHERE install_id = ? AND seq = ?",
                arguments: [try batch.encoded(), row["install_id"] as String, row["seq"] as Int])
        }
    }
}

/// Persistence of `ZoneFilterState` per stream, written in the commit transaction.
enum FilterStateRows {
    private struct Stored: Codable {
        var previousRaw: Point?
        var previousRawInside: Bool
        var held: Point?
        var previousRawPosition: HubRecoveryPosition?
        var heldPosition: HubRecoveryPosition?
        /// A watch stream's latest raw fix time taken in, in store milliseconds: no position, and kept when a scrub
        /// leaves the state with nothing but an owed break, so a late batch is still known to be late (round 3
        /// medium 2). Absent in rows an older build wrote.
        var latestRawMs: Int64?
    }

    struct Admissions: Equatable {
        var previousRaw: HubRecoveryPosition?
        var held: HubRecoveryPosition?
    }

    /// The latest raw fix time the stream has taken in, for lateness; nil when nothing is known.
    static func watermark(_ stream: String, _ db: Database) throws -> Int64? {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM filter_state WHERE stream = ?", arguments: [stream]),
              let s = try? JSONDecoder().decode(Stored.self, from: data)
        else { return nil }
        return [s.latestRawMs, s.previousRaw?.timestamp.storeMilliseconds, s.held?.timestamp.storeMilliseconds]
            .compactMap { $0 }.max()
    }

    static func load(_ stream: String, _ db: Database) throws -> ZoneFilterState {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM filter_state WHERE stream = ?", arguments: [stream])
        else { return ZoneFilterState() }
        let s = try JSONDecoder().decode(Stored.self, from: data)
        return ZoneFilterState(previousRaw: s.previousRaw, previousRawInside: s.previousRawInside, held: s.held)
    }

    static func admissions(_ stream: String, _ db: Database) throws -> Admissions {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM filter_state WHERE stream = ?", arguments: [stream])
        else { return Admissions(previousRaw: nil, held: nil) }
        let stored = try JSONDecoder().decode(Stored.self, from: data)
        return Admissions(previousRaw: stored.previousRawPosition, held: stored.heldPosition)
    }

    /// Rewrites every stored state so none holds a fix inside the current zones or `areas` (#89): states an older
    /// build saved, held points a zone saved since now covers, and points an area delete removes. Runs at open,
    /// after each zone write and in each area delete. A row that cannot be read is removed rather than left to
    /// block the open or a zone save; its stream starts afresh.
    static func dropInterior(areas: [ZoneCircle] = [], _ db: Database) throws {
        let zones = try GRDBZoneStore.circles(db) + areas
        let streams = try String.fetchAll(db, sql: "SELECT stream FROM filter_state")
        for stream in streams {
            guard let state = try? load(stream, db) else {
                try db.execute(sql: "DELETE FROM filter_state WHERE stream = ?", arguments: [stream])
                continue
            }
            let clean = state.withoutInterior(zones: zones)
            if clean != state { try save(clean, stream: stream, db) }
        }
    }

    /// Removes the last raw point and the held point day deletes cover from every stored state, as
    /// `GRDBPointSink.guardAfterPurge` does for the next delivery. The break the stream owes and a watch stream's
    /// watermark stay.
    static func dropCovered(by tombstones: [Tombstone], _ db: Database) throws {
        guard !tombstones.isEmpty else { return }
        for stream in try String.fetchAll(db, sql: "SELECT stream FROM filter_state") {
            guard let stored = try? load(stream, db) else {
                try db.execute(sql: "DELETE FROM filter_state WHERE stream = ?", arguments: [stream])
                continue
            }
            var state = stored
            if let held = state.held, tombstones.contains(where: { $0.covers(held) }) {
                state.held = nil
                state.previousRawInside = state.previousRawInside || held.breakBefore
            }
            if state.held == nil, let raw = state.previousRaw, tombstones.contains(where: { $0.covers(raw) }) {
                state.previousRaw = nil
            }
            if state != stored { try save(state, stream: stream, db) }
        }
    }

    /// Leaves the stream owing a break: the next point it stores starts a new segment. The rest of the state (the
    /// last raw point, a held point) is kept, so an edge from there is still judged against the zones.
    static func oweBreak(_ stream: String, _ db: Database) throws {
        var state = try load(stream, db)
        state.previousRawInside = true
        try save(state, stream: stream, db)
    }

    /// A fresh state (after `finish`) removes the row, unless a watch stream has a watermark to keep.
    static func save(
        _ state: ZoneFilterState, stream: String, admissions supplied: Admissions? = nil, latestRawMs: Int64? = nil,
        _ db: Database
    ) throws {
        let existing: Stored?
        if let data = try Data.fetchOne(db, sql: "SELECT state FROM filter_state WHERE stream = ?", arguments: [stream]) {
            existing = try? JSONDecoder().decode(Stored.self, from: data)
        } else {
            existing = nil
        }
        let mark: Int64? = stream.hasPrefix("watch:")
            ? [latestRawMs, try watermark(stream, db), state.previousRaw?.timestamp.storeMilliseconds,
               state.held?.timestamp.storeMilliseconds]
                .compactMap { $0 }.max()
            : nil
        if state == ZoneFilterState(), mark == nil {
            try db.execute(sql: "DELETE FROM filter_state WHERE stream = ?", arguments: [stream])
            return
        }
        let previousPosition: HubRecoveryPosition?
        let heldPosition: HubRecoveryPosition?
        if let supplied {
            previousPosition = supplied.previousRaw
            heldPosition = supplied.held
        } else {
            previousPosition = sameFixKey(state.previousRaw, existing?.previousRaw) ? existing?.previousRawPosition : nil
            heldPosition = sameFixKey(state.held, existing?.held) ? existing?.heldPosition : nil
        }
        let data = try JSONEncoder().encode(Stored(
            previousRaw: state.previousRaw, previousRawInside: state.previousRawInside, held: state.held,
            previousRawPosition: previousPosition, heldPosition: heldPosition, latestRawMs: mark))
        try db.execute(
            sql: """
                INSERT INTO filter_state (stream, state) VALUES (?, ?)
                ON CONFLICT (stream) DO UPDATE SET state = excluded.state
                """,
            arguments: [stream, data])
    }

    private static func sameFixKey(_ left: Point?, _ right: Point?) -> Bool {
        guard let left, let right else { return false }
        return left.timestamp.storeMilliseconds == right.timestamp.storeMilliseconds && left.source == right.source
    }
}
