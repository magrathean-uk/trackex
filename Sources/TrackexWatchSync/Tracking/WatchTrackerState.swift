import Foundation
import TrackexCore

/// Everything the tracker keeps across launches. Points themselves live in `WatchBatchQueue`. Decoding is
/// tolerant: a member missing from the file (one a later build added) takes its default, so an app update
/// never resets the armed state.
public struct TrackerSnapshot: Codable, Sendable {
    /// Used until the phone's first context arrives; the phone's `stale_after_s` replaces it. The phone's own default.
    static let defaultStaleAfter: TimeInterval = 300

    public var policy = WatchTrackingPolicy(staleAfter: TrackerSnapshot.defaultStaleAfter)
    public var phoneZones: [ZoneCircle] = []
    public var appliedConfigVersion: Int?
    public var boot: BootRecord?
    public var zoneSleep = ZoneSleepTracker()
    public var filterState = StoredFilterState()
    public var reArm = ReArmEpisode()
    /// Where the distance signal measures from while the phone is absent; set where the phone was last
    /// heard, moved by each signal.
    public var motionAnchor: MotionAnchor?
    /// The open outing's identifier, nil between outings.
    public var outingID: String?

    public var zones: ZoneSet { ZoneSet(circles: phoneZones) }

    /// Nothing is tracked, yet the filter state is that of a running stretch: the stretch ended without its last
    /// point released and its route break noted (`ZoneFiltering.finishStretch` leaves neither).
    public var hasUnfinishedStretch: Bool {
        !policy.isTracking && (filterState.held != nil || filterState.previousRaw != nil)
    }

    private enum CodingKeys: String, CodingKey {
        case policy, phoneZones, appliedConfigVersion, boot, zoneSleep, filterState, reArm
        case motionAnchor, outingID
    }

    public init() {}

    public init(from decoder: any Decoder) throws {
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
        filterState = StoredFilterState(filterState.state.withoutInterior(zones: phoneZones))
        outingID = try c.decodeIfPresent(String.self, forKey: .outingID)
    }

    /// Positions inside a zone, or possibly inside one, stay in memory only: the motion anchor is written to the
    /// file only when the zones do not withhold it (`ZoneSet.withholds`).
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(policy, forKey: .policy)
        try c.encode(phoneZones, forKey: .phoneZones)
        try c.encodeIfPresent(appliedConfigVersion, forKey: .appliedConfigVersion)
        try c.encodeIfPresent(boot, forKey: .boot)
        try c.encode(zoneSleep, forKey: .zoneSleep)
        try c.encode(StoredFilterState(filterState.state.withoutInterior(zones: phoneZones)), forKey: .filterState)
        try c.encode(reArm, forKey: .reArm)
        try c.encodeIfPresent(Self.persistable(motionAnchor, phoneZones), forKey: .motionAnchor)
        try c.encodeIfPresent(outingID, forKey: .outingID)
    }

    private static func persistable(_ anchor: MotionAnchor?, _ zones: [ZoneCircle]) -> MotionAnchor? {
        guard let anchor, !ZoneSet(circles: zones).withholds(anchor.point) else { return nil }
        return anchor
    }
}

/// `ZoneFilterState` as stored: the held point is persisted with the points the filter released.
public struct StoredFilterState: Codable, Hashable, Sendable {
    public var previousRaw: Point?
    public var previousRawInside = false
    public var held: Point?

    public init() {}

    public init(_ state: ZoneFilterState) {
        previousRaw = state.previousRaw
        previousRawInside = state.previousRawInside
        held = state.held
    }

    public var state: ZoneFilterState {
        ZoneFilterState(previousRaw: previousRaw, previousRawInside: previousRawInside, held: held)
    }
}

/// The tracker's state file. A missing file starts a fresh state. A file that exists but cannot be read
/// (before the first unlock after a restart) is left alone and read again later; one that cannot be decoded
/// is moved aside, never written over.
public struct TrackerStateFile: Sendable {
    public enum Loaded: Sendable {
        case loaded(TrackerSnapshot)
        case missing
        /// The file exists but could not be read now.
        case unreadable(String)
        /// The file could not be decoded and was moved to `movedTo`.
        case setAside(String, movedTo: URL)
    }

    let url: URL

    public init(url: URL) { self.url = url }

    public func load() -> Loaded {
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

    public func save(_ snapshot: TrackerSnapshot) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// Where the tracker keeps its files. Installed apps already hold their install identifier, unacknowledged batches and
/// logs under these names, so the names never change.
public enum TrackerPaths {
    public static var support: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("trackex", isDirectory: true)
    }

    public static var state: URL { support.appendingPathComponent("tracker-state.json") }
    public static var sync: URL { support.appendingPathComponent("watch-sync.json") }
    /// The queue's witness (#88): beside the folder, so that a copy of the folder does not carry it.
    public static var syncWitness: URL { support.deletingLastPathComponent().appendingPathComponent("watch-sync-witness.json") }
    public static var diagnostics: URL { support.appendingPathComponent("diagnostics", isDirectory: true) }
}

public struct MotionAnchor: Codable, Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double
    /// Metres; nil when unknown, also in a file from an older build. Unknown is withheld whenever there is a zone.
    public let accuracy: Double?

    public init(latitude: Double, longitude: Double, accuracy: Double? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.accuracy = accuracy
    }

    public init(_ fix: WatchFix) {
        self.init(latitude: fix.latitude, longitude: fix.longitude, accuracy: fix.horizontalAccuracy)
    }

    public var coordinate: Coordinate { Coordinate(latitude: latitude, longitude: longitude) }

    /// The anchor as the admission rule reads a Watch position; the time plays no part in it.
    fileprivate var point: Point {
        Point(
            timestamp: Date(timeIntervalSince1970: 0), utcOffsetMinutes: 0, latitude: latitude, longitude: longitude,
            altitude: nil, horizontalAccuracy: accuracy ?? -1, speed: -1, course: -1, source: .watch)
    }
}
