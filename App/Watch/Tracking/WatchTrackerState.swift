import Foundation
import TrackexCore
import TrackexWatchSync

/// Everything the tracker keeps across launches. Points themselves live in `WatchBatchQueue`. Decoding is
/// tolerant: a member missing from the file (one a later build added) takes its default, so an app update
/// never resets the armed state.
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
    /// A: where the distance signal measures from; set where the phone was last heard, moved by each signal.
    var motionAnchor: MotionAnchor?
    /// A: `motionAnchor` is the phone's own fix from an answer that put it near. A fix that moves away from it
    /// asks the phone again even while the heartbeat is fresh, and heartbeats do not move it.
    var anchorAtPhone = false
    /// Where the phone was left: its own fix from an answer that put it near, or where the watch was when the
    /// last fresh phone heartbeat arrived.
    var phonePosition: MotionAnchor?
    /// The open pilot outing's identifier, nil between outings.
    var outingID: String?

    var zones: ZoneSet { ZoneSet(circles: phoneZones + (testZone.map { [$0] } ?? [])) }

    private enum CodingKeys: String, CodingKey {
        case policy, phoneZones, testZone, testZoneRadius, appliedConfigVersion, boot, zoneSleep, filterState, reArm
        case nudge, motionAnchor, anchorAtPhone, phonePosition, outingID
    }

    init() {}

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        policy = try c.decodeIfPresent(WatchTrackingPolicy.self, forKey: .policy) ?? policy
        phoneZones = try c.decodeIfPresent([ZoneCircle].self, forKey: .phoneZones) ?? phoneZones
        testZone = try c.decodeIfPresent(ZoneCircle.self, forKey: .testZone)
        testZoneRadius = try c.decodeIfPresent(Double.self, forKey: .testZoneRadius) ?? testZoneRadius
        appliedConfigVersion = try c.decodeIfPresent(Int.self, forKey: .appliedConfigVersion)
        boot = try c.decodeIfPresent(BootRecord.self, forKey: .boot)
        zoneSleep = try c.decodeIfPresent(ZoneSleepTracker.self, forKey: .zoneSleep) ?? zoneSleep
        filterState = try c.decodeIfPresent(StoredFilterState.self, forKey: .filterState) ?? filterState
        reArm = try c.decodeIfPresent(ReArmEpisode.self, forKey: .reArm) ?? reArm
        nudge = try c.decodeIfPresent(NudgeGate.self, forKey: .nudge) ?? nudge
        motionAnchor = try c.decodeIfPresent(MotionAnchor.self, forKey: .motionAnchor)
        anchorAtPhone = try c.decodeIfPresent(Bool.self, forKey: .anchorAtPhone) ?? anchorAtPhone
        phonePosition = try c.decodeIfPresent(MotionAnchor.self, forKey: .phonePosition)
        outingID = try c.decodeIfPresent(String.self, forKey: .outingID)
    }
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

/// The tracker's state file. A missing file starts a fresh state. A file that exists but cannot be read
/// (before the first unlock after a restart) is left alone and read again later; one that cannot be decoded
/// is moved aside, never written over.
struct TrackerStateFile {
    enum Loaded {
        case loaded(TrackerSnapshot)
        case missing
        /// The file exists but could not be read now.
        case unreadable(String)
        /// The file could not be decoded and was moved to `movedTo`.
        case setAside(String, movedTo: URL)
    }

    let url: URL

    func load() -> Loaded {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else { return .missing }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return .unreadable("\(error)")
        }
        do {
            return .loaded(try JSONDecoder().decode(TrackerSnapshot.self, from: data))
        } catch {
            let stamp = Int(Date().timeIntervalSince1970)
            let aside = url.deletingLastPathComponent().appendingPathComponent("tracker-state-unreadable-\(stamp).json")
            do {
                try manager.moveItem(at: url, to: aside)
            } catch let moveError {
                return .unreadable("\(error); not moved aside: \(moveError)")
            }
            return .setAside("\(error)", movedTo: aside)
        }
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

struct MotionAnchor: Codable, Equatable {
    let latitude: Double
    let longitude: Double

    init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    init(_ fix: WatchFix) {
        self.init(latitude: fix.latitude, longitude: fix.longitude)
    }

    init(_ fix: PresenceAnswer.Fix) {
        self.init(latitude: fix.latitude, longitude: fix.longitude)
    }

    var coordinate: Coordinate { Coordinate(latitude: latitude, longitude: longitude) }
}
