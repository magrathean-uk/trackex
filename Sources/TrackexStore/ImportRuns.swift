import Foundation
import GRDB
import TrackexCore

/// The independently verified position when the user requests an import undo.
public enum ImportUndoRecovery {
    @TaskLocal public static var position: HubRecoveryPosition?
}

/// One import as the Import screen lists it: a GPX file or a Health run that stored points (IMP-12).
public struct ImportRun: Sendable, Hashable, Identifiable {
    /// Where the undo's hub delete stands.
    public enum HubUndo: Sendable, Hashable {
        /// Waiting in the outbox (behind any batch in flight).
        case pending
        /// The hub removed the keys.
        case done
        /// The hub refused the delete; the points are gone from the phone only.
        case refused(String)
    }

    /// Whether the whole file or Health run went in.
    public enum Completion: Sendable, Hashable {
        /// Imported before the store kept this.
        case unknown
        /// Still running, or cut off part way: cancelled, failed, or the app was ended.
        case unfinished
        case finished(Date)
    }

    public var id: Int64
    public var source: PointSource
    public var title: String
    public var created: Date
    public var firstDay: LocalDay
    public var lastDay: LocalDay
    /// Points the import stored.
    public var pointCount: Int
    /// When it was undone; nil while it stands.
    public var undone: Date?
    /// Nil while it stands.
    public var hubUndo: HubUndo?
    /// Keys the hub left in place on undo because an earlier import (on this or an earlier install) wrote
    /// them there first (DEC-060); 0 until the hub replied.
    public var hubKept: Int = 0
    public var completion: Completion = .unknown
    /// Points the file held, before zones, deletions and duplicates took any out; nil when it was not known.
    public var expectedCount: Int?

    public init(
        id: Int64, source: PointSource, title: String, created: Date, firstDay: LocalDay, lastDay: LocalDay,
        pointCount: Int, undone: Date? = nil, hubUndo: HubUndo? = nil, hubKept: Int = 0,
        completion: Completion = .unknown, expectedCount: Int? = nil
    ) {
        self.id = id
        self.source = source
        self.title = title
        self.created = created
        self.firstDay = firstDay
        self.lastDay = lastDay
        self.pointCount = pointCount
        self.undone = undone
        self.hubUndo = hubUndo
        self.hubKept = hubKept
        self.completion = completion
        self.expectedCount = expectedCount
    }
}

/// What one undo operation asks the hub to delete (`POST /v1/points/delete-keys`): one import source, the
/// token of the run that stored the keys, and their timestamps.
public struct UndoKeys: Sendable, Hashable {
    public var source: PointSource
    public var run: String
    public var timestamps: [Date]
}

/// The import an undo-capable sink stores its points under: a fresh token per GPX file or Health run,
/// so the run's row is created by its first commit that stores a point, inside that transaction.
public struct ImportRunTag: Sendable, Hashable {
    let token: String
    let source: PointSource
    let title: String
    var expected: Int?
}

/// Import runs and their undo (DEC-058): the points of one run are hidden at once and removed, and the hub is told
/// through a third kind of delete in the outbox FIFO, which names their keys (source and timestamps) and
/// nothing else. The removed keys stay as permanent tombstones, so a re-import of the same points is
/// dropped as deleted, as it is on the hub.
extension PhoneStore {
    /// Most keys one hub request names (the ingest batch limit).
    static let undoKeysPerOperation = Contract.maxOverlandFeatures

    /// The newest import runs that stored points, newest first, with their undo state.
    public func importRuns(limit: Int = 20) async throws -> [ImportRun] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT r.id, r.source, r.title, r.created_ms, r.first_day, r.last_day, r.point_count, r.undone_ms,
                       r.finished_ms, r.expected_count, r.undo_next_ms IS NOT NULL AS removing,
                       (SELECT COUNT(*) FROM outbox_operation o
                        WHERE o.delete_import = r.id AND o.state IN ('queued', 'in_flight')) AS waiting,
                       (SELECT o.error_code FROM outbox_operation o
                        WHERE o.delete_import = r.id AND o.state = 'quarantined' ORDER BY o.id LIMIT 1) AS refused,
                       (SELECT COALESCE(SUM(o.hub_kept), 0) FROM outbox_operation o
                        WHERE o.delete_import = r.id AND o.state = 'acknowledged') AS kept
                FROM import_run r WHERE r.point_count > 0 ORDER BY r.id DESC LIMIT ?
                """, arguments: [limit]).compactMap { row in
                guard let source = PointSource(rawValue: row["source"]),
                      let first = LocalDay(row["first_day"]), let last = LocalDay(row["last_day"])
                else { return nil }
                let undoneMs: Int64? = row["undone_ms"]
                var hub: ImportRun.HubUndo?
                if undoneMs != nil {
                    let waiting: Int = row["waiting"]
                    if let code: String = row["refused"] {
                        hub = .refused(code)
                    } else {
                        hub = waiting > 0 || (row["removing"] as Bool) ? .pending : .done
                    }
                }
                return ImportRun(
                    id: row["id"], source: source, title: row["title"], created: Date(storeMilliseconds: row["created_ms"]),
                    firstDay: first, lastDay: last, pointCount: row["point_count"],
                    undone: undoneMs.map(Date.init(storeMilliseconds:)), hubUndo: hub, hubKept: row["kept"],
                    completion: Self.completion(finishedMs: row["finished_ms"]), expectedCount: row["expected_count"])
            }
        }
    }

    /// Migration 0029 marked the runs from before it with -1.
    private static func completion(finishedMs: Int64?) -> ImportRun.Completion {
        guard let finishedMs else { return .unfinished }
        return finishedMs < 0 ? .unknown : .finished(Date(storeMilliseconds: finishedMs))
    }

    /// Stamps freshly stored points with their import run, creating the run with the commit that stores
    /// its first point. Throws for a run already undone, so nothing is stored under it afterwards.
    static func record(_ tag: ImportRunTag, points: [(id: Int64, day: LocalDay)], nowMs: Int64, _ db: Database) throws {
        guard let first = points.lazy.map(\.day).min(), let last = points.lazy.map(\.day).max() else { return }
        if let undone = try Row.fetchOne(
            db, sql: "SELECT undone_ms FROM import_run WHERE token = ?", arguments: [tag.token]),
           (undone["undone_ms"] as Int64?) != nil {
            throw StoreError.importUndone
        }
        try db.execute(
            sql: """
                INSERT INTO import_run (token, source, title, created_ms, first_day, last_day, point_count, expected_count)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (token) DO UPDATE SET
                    first_day = min(first_day, excluded.first_day), last_day = max(last_day, excluded.last_day),
                    point_count = point_count + excluded.point_count
                """,
            arguments: [
                tag.token, tag.source.rawValue, tag.title, nowMs, first.description, last.description, points.count,
                tag.expected
            ])
        guard let run = try Int64.fetchOne(db, sql: "SELECT id FROM import_run WHERE token = ?", arguments: [tag.token])
        else { return }
        let stamp = try db.cachedStatement(sql: "UPDATE point SET import_id = ? WHERE id = ?")
        let key = try db.cachedStatement(
            sql: "INSERT OR IGNORE INTO import_run_key (import_id, t_ms) SELECT ?, t_ms FROM point WHERE id = ?")
        for p in points {
            try stamp.execute(arguments: [run, p.id])
            try key.execute(arguments: [run, p.id])
        }
    }
}

extension GRDBPointSink {
    /// The stream of a delivery that is no Watch batch. A route of a GPX file is named after the file, so the last fix
    /// of a run the app was ended in could pass to another file of that name, which then stored it as its own. Each
    /// run therefore has a stream of its own, and removes what an earlier one left in the same route. Nothing is
    /// lost: choosing the earlier file again reads that fix again.
    func importStream(_ origin: PointOrigin, _ db: Database) throws -> String {
        let route = Self.streamKey(origin)
        guard let importRun, importRun.source == .gpx else { return route }
        let own = "\(route)|\(importRun.token)"
        try db.cachedStatement(sql: """
            DELETE FROM filter_state WHERE stream != ? AND (stream = ? OR substr(stream, 1, length(?)) = ?)
            """).execute(arguments: [own, route, "\(route)|", "\(route)|"])
        return own
    }

    /// This sink for an import that reads `points` points, kept with the run its first commit creates.
    public func expecting(_ points: Int) -> GRDBPointSink {
        guard var tag = importRun else { return self }
        tag.expected = points
        return GRDBPointSink(store: store, importRun: tag, managedInputAcceptance: managedInputAcceptance)
    }

    /// Records that this sink's import went in whole; until then its run is listed as unfinished. `tracks` are the
    /// points the import read. An earlier unfinished run of the same import is whole now too, since this one added
    /// what it left out: for Health any earlier run, for GPX one that `continues` finds in `tracks`. Nothing for a
    /// sink that is no import.
    public func finishImportRun(reading tracks: [[Point]] = []) async throws {
        guard let tag = importRun else { return }
        let nowMs = store.clock().storeMilliseconds
        let earlier = try await store.writer.read { db in try Self.unfinishedRuns(like: tag, db) }
        // Built only when there is something to compare, and before the write, so recording does not wait for it.
        let file = FileFixes(earlier.isEmpty || tag.source == .health ? [] : tracks)
        try await store.writer.write { db in
            let finish = try db.cachedStatement(sql: "UPDATE import_run SET finished_ms = ? WHERE id = ? AND finished_ms IS NULL")
            for run in earlier where try tag.source == .health || Self.continues(run, in: file, db) {
                try finish.execute(arguments: [nowMs, run])
            }
            try db.execute(sql: "UPDATE import_run SET finished_ms = ? WHERE token = ?", arguments: [nowMs, tag.token])
        }
    }

    /// The fixes of a file, to look one up by its time alone or with its position. Two can share a time.
    private struct FileFixes {
        private var places: [Int64: Set<Coordinate>] = [:]

        init(_ tracks: [[Point]]) {
            for point in tracks.joined() {
                places[point.timestamp.storeMilliseconds, default: []].insert(point.coordinate)
            }
        }

        func holds(_ time: Int64, at place: Coordinate? = nil) -> Bool {
            guard let known = places[time] else { return false }
            return place.map(known.contains) ?? true
        }
    }

    /// The earlier runs that this import may complete: unfinished, with its source and title and, for a file, its
    /// number of points. Other files can share all three.
    private static func unfinishedRuns(like tag: ImportRunTag, _ db: Database) throws -> [Int64] {
        try Int64.fetchAll(db, sql: """
            SELECT id FROM import_run WHERE finished_ms IS NULL AND source = ? AND title = ? AND token != ?
                AND (source = 'health' OR expected_count = ?)
            """, arguments: [tag.source.rawValue, tag.title, tag.token, tag.expected])
    }

    /// Whether `file` is the one `run` was cut off in: it holds every fix that `run` stored, by time and position, or
    /// by the time alone, which the run keeps for its undo, for one deleted since. The rim points of zones are in no
    /// file and do not count; a deleted one cannot be told from a fix, and then the run stays unfinished, as one with
    /// nothing to go by does.
    private static func continues(_ run: Int64, in file: FileFixes, _ db: Database) throws -> Bool {
        var stored: [Int64: Coordinate?] = [:]
        let points = try Row.fetchCursor(
            db, sql: "SELECT t_ms, lat, lon, synthetic FROM point WHERE import_id = ?", arguments: [run])
        while let row = try points.next() {
            let rim: Bool = row["synthetic"]
            stored[row["t_ms"]] = .some(rim ? nil : Coordinate(latitude: row["lat"], longitude: row["lon"]))
        }
        var compared = false
        let keys = try Int64.fetchCursor(db, sql: "SELECT t_ms FROM import_run_key WHERE import_id = ?", arguments: [run])
        while let time = try keys.next() {
            if let kept = stored[time] {
                guard let place = kept else { continue }
                guard file.holds(time, at: place) else { return false }
            } else {
                guard file.holds(time) else { return false }
            }
            compared = true
        }
        return compared
    }
}
