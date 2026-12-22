import Foundation

/// `GET /v1/tiles/summary` (v1.1, additive; docs/api/hub-v1.md): what the map needs while it draws from tiles,
/// instead of the whole-history tracks read. A hub without it answers 404 and the map reads the coarsest level
/// as before. The reply is bounded: days go as a bitmap, the box comes from the hub's maintained R*Tree root.
public struct RouteTileSummary: Sendable, Hashable {
    /// A box in degrees around every day's points (the hub's point boxes, so somewhat wider than the points).
    public struct Bounds: Sendable, Hashable {
        public var west: Double
        public var south: Double
        public var east: Double
        public var north: Double

        public init(west: Double, south: Double, east: Double, north: Double) {
            self.west = west
            self.south = south
            self.east = east
            self.north = north
        }
    }

    /// Moves whenever any tile validator can move (a day's points or the hub's tile builder changed); tiles
    /// are revalidated only when it did.
    public var revision: String
    /// The hub's deletion sequence: raised by every point the hub deletes (a day, an area, an import undo, from
    /// any client), never lowered. The tile cache is dropped whenever it differs from the one the cache was
    /// filled under, so a purge that leaves its day listed never draws from an older tile.
    public var deletions: Int64
    /// The days with drawn geometry, ascending: the day list a whole-history tracks reply would give (sent as a
    /// bitmap over the span from the first to the last, so the reply stays small).
    public var days: [LocalDay]
    /// Level-3 vertices of the history (days the hub has not built yet count none).
    public var vertices: Int
    /// The hub's points (built or not): with `vertices`, how large the history is while the hub still warms.
    public var points: Int
    /// Days with points the hub has not built yet (warming after an ingest or a migration).
    public var cold: Int
    /// Nil when the hub holds no points.
    public var bounds: Bounds?

    public init(
        revision: String, days: [LocalDay], vertices: Int, bounds: Bounds?, deletions: Int64 = 0, points: Int = 0,
        cold: Int = 0
    ) {
        self.revision = revision
        self.deletions = deletions
        self.days = days
        self.vertices = vertices
        self.points = points
        self.cold = cold
        self.bounds = bounds
    }

    /// The longest summary the phone accepts. The hub caps its reply at 1 MiB: the day bitmap of every date
    /// from year 1 to 9999 is about 610 KB in base64.
    public static let maxBytes = 4 * 1_048_576
    /// The longest day span a bitmap may cover: years 1 to 9999.
    static let maxSpan = 3_652_059

    /// Decodes a reply body; unknown fields are ignored (later hubs may add some). Throws on a missing field, a
    /// day bitmap that does not match its span or day count, a negative count or a box outside the globe.
    public static func decode(_ data: Data) throws -> RouteTileSummary {
        let wire = try JSONDecoder().decode(RouteTileSummaryWire.self, from: data)
        let days = try wire.days.map { try Self.days(from: $0, expecting: wire.dayCount) } ?? []
        guard wire.vertices >= 0, wire.points >= 0, wire.cold >= 0, wire.deletions >= 0, !wire.revision.isEmpty,
              wire.dayCount == Int64(days.count)
        else { throw RouteTileSummaryError.malformed }
        var bounds: Bounds?
        if let box = wire.bounds {
            guard (-180...180).contains(box.west), (-180...180).contains(box.east), box.west <= box.east,
                  (-90...90).contains(box.south), (-90...90).contains(box.north), box.south <= box.north
            else { throw RouteTileSummaryError.malformed }
            bounds = Bounds(west: box.west, south: box.south, east: box.east, north: box.north)
        }
        // Int64 on the wire: `Int` is 32 bits on the watch, so a count past it saturates.
        return RouteTileSummary(
            revision: wire.revision, days: days, vertices: Int(clamping: wire.vertices), bounds: bounds,
            deletions: wire.deletions, points: Int(clamping: wire.points), cold: Int(clamping: wire.cold))
    }

    /// The days of a bitmap: bit i (byte i / 8, least significant bit first) is day `first` + i.
    /// The set bits are counted first, so a reply whose `day_count` disagrees is refused before any day is built.
    private static func days(from bitmap: RouteTileSummaryWire.DayBits, expecting count: Int64) throws -> [LocalDay] {
        guard let first = LocalDay(bitmap.first), let bytes = Data(base64Encoded: bitmap.bits),
              (1...maxSpan).contains(bitmap.span), bytes.count == (bitmap.span + 7) / 8,
              bytes.reduce(0, { $0 + $1.nonzeroBitCount }) == count
        else { throw RouteTileSummaryError.malformed }
        let start = first.civilDayNumber
        var days: [LocalDay] = []
        days.reserveCapacity(Int(count))
        for (index, byte) in bytes.enumerated() where byte != 0 {
            for bit in 0..<8 where byte & (1 << bit) != 0 {
                let offset = index * 8 + bit
                guard offset < bitmap.span, let day = LocalDay(civilDayNumber: start + offset)
                else { throw RouteTileSummaryError.malformed }
                days.append(day)
            }
        }
        return days
    }
}

extension LocalDay {
    /// Days since 1970-01-01 in the proleptic Gregorian calendar (H. Hinnant's `days_from_civil`).
    var civilDayNumber: Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (month + 9) % 12
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    /// The day `number` days after 1970-01-01 (`civil_from_days`), nil outside years 1 to 9999. No calendar
    /// lookup, so a summary of hundreds of thousands of days decodes quickly.
    init?(civilDayNumber number: Int) {
        let z = number + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        guard (1...9999).contains(year) else { return nil }
        self.year = year
        self.month = month
        self.day = day
    }
}

/// The reply as sent: counts in 64 bits whatever the platform's `Int`.
private struct RouteTileSummaryWire: Decodable {
    struct DayBits: Decodable {
        var first: String
        var span: Int
        var bits: String
    }

    var revision: String
    var deletions: Int64
    var days: DayBits?
    var dayCount: Int64
    var vertices: Int64
    var points: Int64
    var cold: Int64
    var bounds: RouteTileSummary.Bounds?

    enum CodingKeys: String, CodingKey {
        case revision, deletions, days, vertices, points, cold, bounds
        case dayCount = "day_count"
    }
}

extension RouteTileSummary.Bounds: Decodable {}

public enum RouteTileSummaryError: Error, Sendable {
    case malformed
}
