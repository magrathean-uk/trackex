import Foundation
import GRDB
import TrackexCore

/// Row mapping for the `point` table.
enum PointRows {
    static let columns = """
        point.id, point.t_ms, point.utc_offset_min, point.lat, point.lon, point.altitude,
        point.horizontal_accuracy, point.speed, point.course, point.source, point.event,
        point.synthetic, point.break_before, point.keep, point.watch_install
        """

    /// Inserts the point; nil when its local identity is already stored. `watchInstall` is the
    /// watch install a watch point came from (its upload `device_id`, DEC-059).
    static func insert(_ p: Point, watchInstall: String? = nil, _ db: Database) throws -> Int64? {
        // Cached: an import runs it once for every point.
        let insert = try db.cachedStatement(
            sql: """
                INSERT INTO point (t_ms, utc_offset_min, day, lat, lon, altitude, horizontal_accuracy,
                                   speed, course, source, event, synthetic, break_before, keep, watch_install)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (t_ms, source) WHERE source != 'watch' OR watch_install IS NULL DO NOTHING
                ON CONFLICT (t_ms, source, watch_install) WHERE source = 'watch' AND watch_install IS NOT NULL DO NOTHING
                """)
        try insert.execute(
            arguments: [
                p.timestamp.storeMilliseconds, p.utcOffsetMinutes, p.day.description, p.latitude, p.longitude,
                p.altitude, p.horizontalAccuracy, p.speed, p.course, p.source.rawValue, p.event?.rawValue,
                p.synthetic, p.breakBefore, p.keep, watchInstall
            ])
        return db.changesCount == 1 ? db.lastInsertedRowID : nil
    }

    /// The row of the same Watch fix, to the millisecond and the position, under another install. A Watch that goes on
    /// as a new install sends every batch it still has again, also one the phone stored under the old one. Two Watches
    /// never measure the same fix.
    static func storedByAnotherInstall(_ p: Point, watchInstall: String, _ db: Database) throws -> Int64? {
        let query = try db.cachedStatement(sql: """
            SELECT id FROM point
            WHERE t_ms = ? AND source = 'watch' AND watch_install IS NOT ? AND lat = ? AND lon = ? LIMIT 1
            """)
        return try Int64.fetchOne(query, arguments: [p.timestamp.storeMilliseconds, watchInstall, p.latitude, p.longitude])
    }

    static func point(_ row: Row) -> Point {
        let event: String? = row["event"]
        let source: String = row["source"]
        return Point(
            timestamp: Date(storeMilliseconds: row["t_ms"]),
            utcOffsetMinutes: row["utc_offset_min"],
            latitude: row["lat"],
            longitude: row["lon"],
            altitude: row["altitude"],
            horizontalAccuracy: row["horizontal_accuracy"],
            speed: row["speed"],
            course: row["course"],
            source: PointSource(rawValue: source) ?? .overland,
            event: event.flatMap(PointEvent.init(rawValue:)),
            synthetic: row["synthetic"],
            breakBefore: row["break_before"],
            keep: row["keep"],
            uploadDeviceID: source == PointSource.watch.rawValue ? row["watch_install"] : nil)
    }
}

/// `Tombstone.covers` with its geometry prepared once (`Tombstone.coverage`).
struct TombstoneCoverage {
    let isArea: Bool
    private let deletedMs: Int64
    private let day: LocalDay?
    private let zones: ZoneSet?

    init(_ tombstone: Tombstone) {
        isArea = tombstone.isArea
        deletedMs = tombstone.deletedMs
        switch tombstone.target {
        case .day(let day):
            self.day = day
            zones = nil
        case .area(let circle):
            day = nil
            zones = ZoneSet(circles: [circle])
        }
    }

    func covers(_ p: Point) -> Bool {
        guard p.timestamp.storeMilliseconds < deletedMs else { return false }
        if let day { return p.calendarDay == day }
        return zones?.contains(p) ?? false
    }
}

/// A permanent deletion record (interface 8).
struct Tombstone {
    var target: DeletionTarget
    var deletedMs: Int64

    var isArea: Bool {
        if case .area = target { return true }
        return false
    }

    /// The point matches the tombstone and is older than its `deleted_at`.
    func covers(_ p: Point) -> Bool {
        guard p.timestamp.storeMilliseconds < deletedMs else { return false }
        switch target {
        case .day(let day): return p.calendarDay == day
        case .area(let circle): return ZoneSet(circles: [circle]).contains(p)
        }
    }

    /// The same test with an area's `ZoneSet` built once, for a filter that asks it of every point.
    var coverage: TombstoneCoverage { TombstoneCoverage(self) }

    static func fetchAll(_ db: Database) throws -> [Tombstone] {
        try Row.fetchAll(db, sql: "SELECT kind, day, lat, lon, radius_m, deleted_ms FROM tombstone ORDER BY id").compactMap { row in
            let kind: String = row["kind"]
            let deleted: Int64 = row["deleted_ms"]
            if kind == "day" {
                let text: String = row["day"]
                return LocalDay(text).map { Tombstone(target: .day($0), deletedMs: deleted) }
            }
            let circle = ZoneCircle(
                centre: Coordinate(latitude: row["lat"], longitude: row["lon"]), radiusMetres: row["radius_m"])
            return Tombstone(target: .area(circle), deletedMs: deleted)
        }
    }
}
