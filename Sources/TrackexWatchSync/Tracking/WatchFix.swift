import Foundation
import TrackexCore

/// One position fix copied out of Core Location, so nothing past the location layer holds a `CLLocation`.
public struct WatchFix: Sendable, Hashable, Codable {
    public var timestamp: Date
    public var latitude: Double
    public var longitude: Double
    /// Metres; nil when unknown.
    public var altitude: Double?
    /// Metres; negative means unknown.
    public var horizontalAccuracy: Double
    /// Metres per second; negative means unknown.
    public var speed: Double
    /// Degrees; negative means unknown.
    public var course: Double
    /// Core Location marks the fix as produced by an accessory. Trackex reads that as "from the phone";
    /// anything else counts as the watch's own GPS.
    public var fromAccessory: Bool
    public var simulated: Bool

    public init(
        timestamp: Date, latitude: Double, longitude: Double, altitude: Double?, horizontalAccuracy: Double,
        speed: Double, course: Double, fromAccessory: Bool, simulated: Bool
    ) {
        self.timestamp = timestamp
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.speed = speed
        self.course = course
        self.fromAccessory = fromAccessory
        self.simulated = simulated
    }

    public var coordinate: Coordinate { Coordinate(latitude: latitude, longitude: longitude) }

    /// `source` of the `fix` diagnostics line.
    public var source: String { fromAccessory ? "phone" : "gps" }

    /// The `ts` of the diagnostics line; the kept point carries the same millisecond. Int64: Int is 32 bits on
    /// the watch (arm64_32), where today's epoch milliseconds would trap.
    public var epochMilliseconds: Int64 { timestamp.epochMilliseconds }

    /// The fix as a presence answer compares it with the phone's.
    public var presenceFix: PresenceAnswer.Fix {
        PresenceAnswer.Fix(latitude: latitude, longitude: longitude, horizontalAccuracy: horizontalAccuracy, timestamp: timestamp)
    }

    /// The watch point for this fix, its time cut to the millisecond the wire carries.
    public func point(timeZone: TimeZone = .current) -> Point {
        let time = Date(epochMilliseconds: epochMilliseconds)
        return Point(
            timestamp: time, utcOffsetMinutes: timeZone.secondsFromGMT(for: time) / 60,
            latitude: latitude, longitude: longitude, altitude: altitude,
            horizontalAccuracy: horizontalAccuracy < 0 ? -1 : horizontalAccuracy,
            speed: speed < 0 ? -1 : speed,
            course: course < 0 || course >= 360 ? -1 : course,
            source: .watch)
    }
}
