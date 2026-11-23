import Foundation
import TrackexCore
import TrackexWatchSync

/// One position fix copied out of Core Location, so nothing past the location layer holds a `CLLocation`.
struct WatchFix: Sendable, Hashable, Codable {
    var timestamp: Date
    var latitude: Double
    var longitude: Double
    /// Metres; nil when unknown.
    var altitude: Double?
    /// Metres; negative means unknown.
    var horizontalAccuracy: Double
    /// Metres per second; negative means unknown.
    var speed: Double
    /// Degrees; negative means unknown.
    var course: Double
    /// Core Location marks the fix as produced by an accessory. The pilot reads that as "from the phone"
    /// (question 5); anything else counts as the watch's own GPS.
    var fromAccessory: Bool
    var simulated: Bool

    var coordinate: Coordinate { Coordinate(latitude: latitude, longitude: longitude) }

    /// `source` of the `fix` diagnostics line.
    var source: String { fromAccessory ? "phone" : "gps" }

    /// The `ts` of the diagnostics line; the kept point carries the same millisecond. Int64: Int is 32 bits on
    /// the watch (arm64_32), where today's epoch milliseconds would trap.
    var epochMilliseconds: Int64 { timestamp.epochMilliseconds }

    /// The fix as a presence answer compares it with the phone's.
    var presenceFix: PresenceAnswer.Fix {
        PresenceAnswer.Fix(latitude: latitude, longitude: longitude, horizontalAccuracy: horizontalAccuracy, timestamp: timestamp)
    }

    /// The watch point for this fix, its time cut to the millisecond the wire carries.
    func point(timeZone: TimeZone = .current) -> Point {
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

enum PilotPaths {
    static var support: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("trackex", isDirectory: true)
    }

    static var sync: URL { support.appendingPathComponent("watch-sync.json") }
    static var diagnostics: URL { support.appendingPathComponent("diagnostics", isDirectory: true) }
}
