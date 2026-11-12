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

    /// The `ts` of the diagnostics line; the kept point carries the same millisecond.
    var epochMilliseconds: Int { Int((timestamp.timeIntervalSince1970 * 1000).rounded()) }

    /// The watch point for this fix, its time cut to the millisecond the wire carries.
    func point(timeZone: TimeZone = .current) -> Point {
        let time = Date(timeIntervalSince1970: Double(epochMilliseconds) / 1000)
        return Point(
            timestamp: time, utcOffsetMinutes: timeZone.secondsFromGMT(for: time) / 60,
            latitude: latitude, longitude: longitude, altitude: altitude,
            horizontalAccuracy: horizontalAccuracy < 0 ? -1 : horizontalAccuracy,
            speed: speed < 0 ? -1 : speed,
            course: course < 0 || course >= 360 ? -1 : course,
            source: .watch)
    }
}

/// An open phone-less outing (`outing_start` to `outing_end`).
struct PilotOuting: Codable, Hashable {
    var id: String
    var started: Date
}

/// Everything the pilot keeps across launches, saved as one file after every change.
struct PilotSnapshot: Codable {
    static let defaultStaleAfter: TimeInterval = 180

    var policy = WatchTrackingPolicy(mode: .a, staleAfter: PilotSnapshot.defaultStaleAfter)
    /// The test zone set on the Diagnostics screen.
    var testZone: ZoneCircle?
    var testZoneRadius: Double = ZoneSet.defaultRadiusMetres
    /// Zones from the phone context.
    var phoneZones: [ZoneCircle] = []
    /// The phone context `config_version` whose mode was last applied; a later version overrides the
    /// mode set on the watch, a replay of the same one does not.
    var appliedConfigVersion: Int?
    var boot: BootRecord?
    var outing: PilotOuting?
    var zone = ZoneSleepTracker()
    /// The location demand the app held when last saved, so the next process can tell what ended.
    var heldDemand = WatchTrackingPolicy.LocationDemand.none.name
    /// The last fix taken while the phone counted as present: where the phone was left.
    var lastPresentFix: WatchFix?
    var phase = 1

    var zones: ZoneSet { ZoneSet(circles: phoneZones + (testZone.map { [$0] } ?? [])) }
}

/// The snapshot file. A missing or unreadable file starts a fresh pilot state.
struct PilotStateFile {
    let url: URL

    func load() -> PilotSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PilotSnapshot.self, from: data)
    }

    func save(_ snapshot: PilotSnapshot) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

enum PilotPaths {
    static var support: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("trackex", isDirectory: true)
    }

    static var state: URL { support.appendingPathComponent("pilot-state.json") }
    static var sync: URL { support.appendingPathComponent("watch-sync.json") }
    static var diagnostics: URL { support.appendingPathComponent("diagnostics", isDirectory: true) }
}
