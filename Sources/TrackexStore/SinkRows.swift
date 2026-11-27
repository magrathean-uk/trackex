import Foundation
import GRDB
import TrackexCore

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
