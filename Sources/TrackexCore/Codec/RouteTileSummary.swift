import Foundation

/// `GET /v1/tiles/summary` (v1.1, additive; docs/api/hub-v1.md): what the map needs while it draws from tiles,
/// instead of the whole-history tracks read. A hub without it answers 404 and the map reads the coarsest level
/// as before.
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
    /// The days with drawn geometry, ascending: the day list a whole-history tracks reply would give.
    public var days: [LocalDay]
    /// Level-3 vertices of the history (days the hub has not built yet count none).
    public var vertices: Int
    /// Nil when the hub holds no points.
    public var bounds: Bounds?

    public init(revision: String, days: [LocalDay], vertices: Int, bounds: Bounds?) {
        self.revision = revision
        self.days = days
        self.vertices = vertices
        self.bounds = bounds
    }

    /// The longest summary the phone accepts (about 300 years of days).
    public static let maxBytes = 4 * 1_048_576

    /// Decodes a reply body; unknown fields are ignored (later hubs may add some). Throws on a missing field, a
    /// day that is not `YYYY-MM-DD`, a negative count or a box outside the globe.
    public static func decode(_ data: Data) throws -> RouteTileSummary {
        let wire = try JSONDecoder().decode(RouteTileSummaryWire.self, from: data)
        var days: [LocalDay] = []
        days.reserveCapacity(wire.days.count)
        for text in wire.days {
            guard let day = LocalDay(text) else { throw RouteTileSummaryError.malformed }
            days.append(day)
        }
        guard wire.vertices >= 0, !wire.revision.isEmpty else { throw RouteTileSummaryError.malformed }
        var bounds: Bounds?
        if let box = wire.bounds {
            guard (-180...180).contains(box.west), (-180...180).contains(box.east), box.west <= box.east,
                  (-90...90).contains(box.south), (-90...90).contains(box.north), box.south <= box.north
            else { throw RouteTileSummaryError.malformed }
            bounds = Bounds(west: box.west, south: box.south, east: box.east, north: box.north)
        }
        // Int64 on the wire: `Int` is 32 bits on the watch, so a count past it saturates.
        let vertices = Int(clamping: wire.vertices)
        return RouteTileSummary(revision: wire.revision, days: days, vertices: vertices, bounds: bounds)
    }
}

/// The reply as sent: `vertices` in 64 bits whatever the platform's `Int`.
private struct RouteTileSummaryWire: Decodable {
    var revision: String
    var days: [String]
    var vertices: Int64
    var bounds: RouteTileSummary.Bounds?
}

extension RouteTileSummary.Bounds: Decodable {}

public enum RouteTileSummaryError: Error, Sendable {
    case malformed
}
