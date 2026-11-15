import Foundation
import TrackexCore
import TrackexWatchSync

/// Everything the tracker keeps across launches. Points themselves live in `WatchBatchQueue`.
struct TrackerSnapshot: Codable {
    /// Used until the phone's first context arrives; the phone's `stale_after_s` replaces it.
    static let defaultStaleAfter: TimeInterval = 180

    /// Mechanism A is the default until the M01 gate sets the chosen one (M04-T05).
    var policy = WatchTrackingPolicy(mode: .a, staleAfter: TrackerSnapshot.defaultStaleAfter)
    var phoneZones: [ZoneCircle] = []
    /// The pilot's test zone, kept until M04-T05; it counts as a zone for the filter and the zone sleep.
    var testZone: ZoneCircle?
    var testZoneRadius: Double = ZoneSet.defaultRadiusMetres
    var appliedConfigVersion: Int?
    var boot: BootRecord?
    var zoneSleep = ZoneSleepTracker()
    var filterState = StoredFilterState()
    var reArm = ReArmEpisode()
    var nudge = NudgeGate()
    var motionAnchor: MotionAnchor?

    var zones: ZoneSet { ZoneSet(circles: phoneZones + (testZone.map { [$0] } ?? [])) }
}

/// `ZoneFilterState` as stored: the held point is persisted with the points the filter released.
struct StoredFilterState: Codable, Hashable {
    var previousRaw: Point?
    var previousRawInside = false
    var held: Point?

    init() {}

    init(_ state: ZoneFilterState) {
        previousRaw = state.previousRaw
        previousRawInside = state.previousRawInside
        held = state.held
    }

    var state: ZoneFilterState {
        ZoneFilterState(previousRaw: previousRaw, previousRawInside: previousRawInside, held: held)
    }
}

/// The tracker's state file. A missing or unreadable file starts a fresh state.
struct TrackerStateFile {
    let url: URL

    func load() -> TrackerSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(TrackerSnapshot.self, from: data)
    }

    func save(_ snapshot: TrackerSnapshot) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// The tracker keeps its own state file and shares the pilot's sync queue and diagnostics directory, so the
/// install identifier and its unacknowledged batches carry over from the pilot.
enum TrackerPaths {
    static var state: URL { PilotPaths.support.appendingPathComponent("tracker-state.json") }
    static var sync: URL { PilotPaths.sync }
    static var diagnostics: URL { PilotPaths.diagnostics }
}

struct MotionAnchor: Codable {
    let latitude: Double
    let longitude: Double
}
