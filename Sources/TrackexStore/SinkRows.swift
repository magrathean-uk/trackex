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

    /// Rewrites every stored state so none holds a fix inside the current zones (#89): states an older build
    /// saved, and held points a zone saved since now covers. Runs at open and after each zone write.
    static func dropInterior(_ db: Database) throws {
        let zones = try GRDBZoneStore.circles(db)
        guard !zones.isEmpty else { return }
        let rows = try Row.fetchAll(db, sql: "SELECT stream, state FROM filter_state")
        for row in rows {
            let stream: String = row["stream"]
            let state = try load(stream, db)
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
