import Foundation
import TrackexCore
import TrackexWatchSync

/// Everything the tracker keeps across launches. Points themselves live in `WatchBatchQueue`. Decoding is
/// tolerant: a member missing from the file (one a later build added) takes its default, so an app update
/// never resets the armed state.
struct TrackerSnapshot: Codable {
    /// Used until the phone's first context arrives; the phone's `stale_after_s` replaces it. The phone's own default.
    static let defaultStaleAfter: TimeInterval = 300

    var policy = WatchTrackingPolicy(staleAfter: TrackerSnapshot.defaultStaleAfter)
    var phoneZones: [ZoneCircle] = []
    var appliedConfigVersion: Int?
    var boot: BootRecord?
    var zoneSleep = ZoneSleepTracker()
    var filterState = StoredFilterState()
    var reArm = ReArmEpisode()
    /// Where the distance signal measures from while the phone is absent; set where the phone was last
    /// heard, moved by each signal.
    var motionAnchor: MotionAnchor?
    /// Where the phone was left: where the watch was at the last fresh phone heartbeat (the watch's own
    /// position; no phone position is ever stored).
    var phonePosition: MotionAnchor?
    /// The open pilot outing's identifier, nil between outings.
    var outingID: String?

    var zones: ZoneSet { ZoneSet(circles: phoneZones) }

    private enum CodingKeys: String, CodingKey {
        case policy, phoneZones, appliedConfigVersion, boot, zoneSleep, filterState, reArm
        case motionAnchor, phonePosition, outingID
    }

    init() {}

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        policy = try c.decodeIfPresent(WatchTrackingPolicy.self, forKey: .policy) ?? policy
        phoneZones = try c.decodeIfPresent([ZoneCircle].self, forKey: .phoneZones) ?? phoneZones
        appliedConfigVersion = try c.decodeIfPresent(Int.self, forKey: .appliedConfigVersion)
        boot = try c.decodeIfPresent(BootRecord.self, forKey: .boot)
        zoneSleep = try c.decodeIfPresent(ZoneSleepTracker.self, forKey: .zoneSleep) ?? zoneSleep
        filterState = try c.decodeIfPresent(StoredFilterState.self, forKey: .filterState) ?? filterState
        reArm = try c.decodeIfPresent(ReArmEpisode.self, forKey: .reArm) ?? reArm
        // A file an older build wrote may hold positions inside a zone: they are dropped on open.
        motionAnchor = Self.persistable(try c.decodeIfPresent(MotionAnchor.self, forKey: .motionAnchor), phoneZones)
        phonePosition = Self.persistable(try c.decodeIfPresent(MotionAnchor.self, forKey: .phonePosition), phoneZones)
        filterState = StoredFilterState(filterState.state.withoutInterior(zones: phoneZones))
        outingID = try c.decodeIfPresent(String.self, forKey: .outingID)
    }

    /// Positions inside a zone stay in memory only (round 2 review): the motion anchor and where the phone was
    /// left are written to the file only when no zone covers them.
    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(policy, forKey: .policy)
        try c.encode(phoneZones, forKey: .phoneZones)
        try c.encodeIfPresent(appliedConfigVersion, forKey: .appliedConfigVersion)
        try c.encodeIfPresent(boot, forKey: .boot)
        try c.encode(zoneSleep, forKey: .zoneSleep)
        try c.encode(StoredFilterState(filterState.state.withoutInterior(zones: phoneZones)), forKey: .filterState)
        try c.encode(reArm, forKey: .reArm)
        try c.encodeIfPresent(Self.persistable(motionAnchor, phoneZones), forKey: .motionAnchor)
        try c.encodeIfPresent(Self.persistable(phonePosition, phoneZones), forKey: .phonePosition)
        try c.encodeIfPresent(outingID, forKey: .outingID)
    }

    private static func persistable(_ anchor: MotionAnchor?, _ zones: [ZoneCircle]) -> MotionAnchor? {
        guard let anchor, !ZoneSet(circles: zones).contains(anchor.coordinate) else { return nil }
        return anchor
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
            let stamp = Int64(Date().timeIntervalSince1970)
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

    var coordinate: Coordinate { Coordinate(latitude: latitude, longitude: longitude) }
}
