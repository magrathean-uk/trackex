import Foundation
import GRDB
import TrackexCore

/// A stored point as an import needs it to tell a second recording of the same trip from the one already held: when
/// and where it was, and whether a line leads to it from the point before.
public struct HeldRecordingPoint: Sendable, Hashable {
    public var milliseconds: Int64
    public var latitude: Double
    public var longitude: Double
    public var breakBefore: Bool

    public init(milliseconds: Int64, latitude: Double, longitude: Double, breakBefore: Bool) {
        self.milliseconds = milliseconds
        self.latitude = latitude
        self.longitude = longitude
        self.breakBefore = breakBefore
    }

    /// `point` as the store would hold it.
    public init(_ point: Point) {
        self.init(
            milliseconds: point.timestamp.storeMilliseconds, latitude: point.latitude, longitude: point.longitude,
            breakBefore: point.breakBefore)
    }
}

extension GRDBPointSink {
    /// The points of `source` stored from `first` to `last`, oldest first. Those an import undo has still to remove
    /// are left out: they are no longer shown.
    public func heldPoints(of source: PointSource, from first: Date, through last: Date) async throws -> [HeldRecordingPoint] {
        try await store.writer.read { db in
            let rows = try Row.fetchCursor(db, sql: """
                SELECT p.t_ms, p.lat, p.lon, p.break_before FROM point p
                WHERE p.source = ? AND p.t_ms >= ? AND p.t_ms <= ?
                  AND NOT EXISTS (SELECT 1 FROM import_run r WHERE r.id = p.import_id AND r.undone_ms IS NOT NULL)
                ORDER BY p.t_ms
                """, arguments: [source.rawValue, first.storeMilliseconds, last.storeMilliseconds])
            var held: [HeldRecordingPoint] = []
            while let row = try rows.next() {
                held.append(HeldRecordingPoint(
                    milliseconds: row["t_ms"], latitude: row["lat"], longitude: row["lon"], breakBefore: row["break_before"]))
            }
            return held
        }
    }

    /// Gives the stored points of an import `source` at `milliseconds` a break, so that nothing stored just before
    /// them is joined to them.
    public func startLines(of source: PointSource, at milliseconds: [Int64]) async throws {
        try await store.writer.write { db in
            for time in milliseconds {
                let ids = try Int64.fetchAll(
                    db, sql: "SELECT id FROM point WHERE t_ms = ? AND source = ?", arguments: [time, source.rawValue])
                for id in ids { try PhoneStore.markBreak(id, db) }
            }
        }
    }

    /// The UTC offset, in minutes, of the point this phone or the Watch recorded closest to `date`; nil when neither
    /// recorded anything within `recordedOffsetReach` of it.
    public func recordedOffsetMinutes(near date: Date) async throws -> Int? {
        let time = date.storeMilliseconds
        let reach = Int64(Self.recordedOffsetReach * 1000)
        return try await store.writer.read { db in
            let before = try Row.fetchOne(db, sql: """
                SELECT t_ms, utc_offset_min FROM point
                WHERE source IN ('phone', 'watch') AND t_ms <= ? AND t_ms >= ? ORDER BY t_ms DESC LIMIT 1
                """, arguments: [time, time - reach])
            let after = try Row.fetchOne(db, sql: """
                SELECT t_ms, utc_offset_min FROM point
                WHERE source IN ('phone', 'watch') AND t_ms > ? AND t_ms <= ? ORDER BY t_ms LIMIT 1
                """, arguments: [time, time + reach])
            let found = [before, after].compactMap { $0 }.map { row -> (distance: Int64, offset: Int) in
                (abs((row["t_ms"] as Int64) - time), row["utc_offset_min"])
            }
            return found.min { $0.distance < $1.distance }?.offset
        }
    }

    /// Six hours: long enough to find the rest of the day's recording, short enough to stay in the place it was made.
    static let recordedOffsetReach: TimeInterval = 6 * 3600
}
