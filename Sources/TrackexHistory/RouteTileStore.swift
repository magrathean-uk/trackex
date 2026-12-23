// Source: teslatlas-service (app/Tesatlas/Features/Trips/VectorRouteTileCache.swift and
// app/Tesatlas/App/Runtime/PerformanceSettings.swift), AGPL-3.0-only. The memory-sized byte and entry
// limits, the epoch that stops a completion from before a clear writing back, and the trim on a memory
// warning; trackex adds the on-disk ETag cache, the 304 path, the reach backoff and the deletion rule.
import Foundation
import Synchronization
import TrackexCore
import TrackexStore

/// Route tiles for the all-time map (`RouteTileProviding`): a memory cache sized to the device, an
/// on-disk cache under Caches keyed by z/x/y with each tile's `ETag`, and the hub behind both.
///
/// A tile in memory is drawn at once. Each `refresh` (every map reload) reads the hub's tile summary
/// (`RouteTileSummary`, kept on disk beside the tiles for offline launches) and marks every tile for one
/// revalidation with `If-None-Match` only when the summary's revision moved since the last one, and at most
/// once per `revalidateInterval` (also the cap without a summary, from a hub without it); a 304 keeps a
/// tile, a 200 replaces it on disk and in memory. A partial tile (the
/// hub still warming a day: no `ETag`, `Cache-Control: no-store`) is drawn from memory only, never written
/// to disk, and asked for again on the next view after `partialRetry`, doubled after each retry that is
/// partial again or fails, up to `backoff` and never inside it (`retryDate` tells the map when); a tile whose
/// download failed with nothing to draw waits the same way, except that a refresh makes it due at once. The
/// disk cache holds at most
/// `diskLimit` bytes; past it the least recently used files (by modification date, touched on every disk
/// read and 304) go first. No request is
/// sent while the hub is unreachable (for `backoff` after a failed request) or not paired; then only
/// cached tiles are served. The cache is dropped whenever the phone's deletions change (a day, an area,
/// an import undo, or the hub confirming one) and whenever a hub tracks reply no longer lists a day the
/// cache was filled under (a deletion made elsewhere), and tiles are not allowed while a day deletion or
/// undo is unconfirmed, so a deleted day never shows from a tile.
///
/// Downloads share one queue across every draw: at most `maxDownloads` requests at once (so at most that
/// many bodies of at most `RouteTilePayload.maxPayloadBytes` are buffered), the most recently asked-for
/// key first; a queued key not asked for again within `queueLifetime` (no longer drawn) is dropped. A hub that answers the tile
/// route with 404 or 400 (a build without tiles, or without payload v2) turns tiles off, so the map draws
/// locally, until a later refresh's probe (through the same queue) is answered.
public final class RouteTileStore: RouteTileProviding, @unchecked Sendable {
    /// Memory limits after Tesatlas's route tile cache: 128 MB up to 4 GB of RAM, 192 MB up to 6 GB,
    /// 256 MB above; at least 4096 entries, one per 64 KB of the byte limit.
    public struct Limits: Sendable, Hashable {
        public var bytes: Int
        public var entries: Int

        public init(bytes: Int, entries: Int) {
            self.bytes = bytes
            self.entries = entries
        }

        public static func forDevice(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Limits {
            let megabyte = 1_048_576
            let bytes: Int
            if physicalMemory <= 4_294_967_296 {
                bytes = 128 * megabyte
            } else if physicalMemory <= 6_442_450_944 {
                bytes = 192 * megabyte
            } else {
                bytes = 256 * megabyte
            }
            return Limits(bytes: bytes, entries: max(4_096, bytes / (64 * 1_024)))
        }
    }

    struct Entry {
        var tile: RouteTile
        var etag: String?
        /// The refresh generation in which the hub last confirmed this tile.
        var checked: Int
        var lastUse: UInt64
        /// Set for a partial tile: it is asked for again from this time, even within its generation.
        var retryAt: Date?
        /// Retries of a partial tile since it was first drawn (partial again, failed or skipped while the
        /// hub is quiet); each doubles the wait before the next, up to `backoff`.
        var retries = 0
    }

    /// A key whose last download failed with no tile in memory to draw: asked for again from `retryAt`, which
    /// moves away with every further failure as a partial tile's does.
    struct Failure {
        var retryAt: Date
        var retries = 0
        /// When it last failed, in `State.tick`: past the limit the one that failed longest ago is forgotten.
        var failedAt: UInt64 = 0
    }

    struct State {
        var stopped = false
        var memory: [RouteTileKey: Entry] = [:]
        var bytes = 0
        var tick: UInt64 = 0
        /// Bumped by every clear; a load that started before it writes nothing back.
        var epoch = 0
        /// Bumped by every refresh; a tile is revalidated once per generation.
        var generation = 0
        var inFlight: Set<RouteTileKey> = []
        /// Keys asked for again while their download ran (`finish`).
        var askedAgain: Set<RouteTileKey> = []
        var failed: [RouteTileKey: Failure] = [:]
        var quietUntil: Date?
        var fingerprint: String?
        /// Bytes of tile files on disk; nil until first counted.
        var diskBytes: Int?
        var trimmingDisk = false
        /// Clears removing files right now: the disk is neither read nor written meanwhile.
        var clearingDisk = 0
        /// Only verified legacy state or the exact managed position may admit map reads.
        var recovery: RouteTileRecovery = .unverified
        var recoveryVerified = false
        /// Keys waiting for a download slot, each with when it was last asked for.
        var queue: [RouteTileKey: Queued] = [:]
        var order: UInt64 = 0
        /// Downloads running now, across every `load`.
        var running = 0
        /// The hub's days the cache was filled under; nil until read from disk.
        var knownDays: Set<LocalDay>?
        var didReadKnownDays = false
        /// The hub's deletion sequence the cache was filled under (`RouteTileSummary.deletions`); nil until read.
        var hubDeletions: Int64?
        var didReadHubDeletions = false
        /// The hub answered a tile request since launch.
        var tilesServed = false
        /// The hub answered the tile route with 404 or 400 since the last successful tile reply.
        var tilesUnsupported = false
        /// `probeKey` is queued or in flight for the probe alone: its reply is not kept.
        var probeOnly = false
        /// The tile summary and the revalidation cap (`RouteTileStore+Summary.swift`).
        var summary = SummaryState()
    }

    struct Queued {
        var requestedAt: Date
        var order: UInt64
    }

    /// A key a load took over, with the epoch and generation it started in.
    struct Claim {
        var key: RouteTileKey
        var epoch: Int
        var generation: Int
        var recovery: RouteTileRecovery
    }

    let state: Mutex<State>
    let recoveryObserver = Mutex<(@Sendable (RouteTileRecoveryHold) -> Void)?>(nil)
    let hub: any HubTileFetching
    let directory: URL
    let limits: Limits
    let diskLimit: Int
    let partialRetry: TimeInterval
    let backoff: TimeInterval
    /// How long the hub's status, and its summary when one is saved, are waited for (`inTime`).
    let replyDeadline: Duration
    /// The least time between two revalidations of the tiles (0: every refresh whose summary moved).
    let revalidateInterval: TimeInterval
    let clock: @Sendable () -> Date
    let deletionState: @Sendable () async throws -> RouteTileDeletionState
    /// The pending tracks with the newest tombstone sequence read before their points (`RouteTileRefresh.deletionSequence`).
    private let pendingTracks: @Sendable () async throws -> (tracks: [DayTrack], deletionSequence: Int64)
    private let isPaired: @Sendable () async -> Bool
    let historyStatus: @Sendable () async throws -> HubHistoryStatus
    let managedHistoryKnown: @Sendable () async -> Bool
    let requiresRecoveryStatus: Bool

    /// Tiles from `tiles`, cached in `directory` (a folder under Caches, never backed up), following the
    /// deletions and pending points of `store` and the pairing of `hub` (the same `HubClient` in the app).
    public convenience init(
        tiles: any HubTileFetching, hub: any HubAPI, store: PhoneStore, directory: URL, limits: Limits = .forDevice(),
        pendingLimit: Int = RouteTileStore.defaultPendingLimit
    ) {
        self.init(
            hub: tiles, directory: directory, limits: limits,
            deletionState: { try await store.routeTileDeletionState() },
            pendingTracks: {
                // Tombstones first: a deletion committed between the two reads has already removed its
                // points, and its higher sequence makes the map leave the day out until the next refresh.
                let tombstones = try await store.historyTombstones()
                let points = try await store.recentPendingPoints(limit: pendingLimit)
                let tracks = PendingTracks.days(from: points, scrub: TombstoneScrub(tombstones: tombstones))
                return (tracks, tombstones.map(\.sequence).max() ?? 0)
            },
            isPaired: {
                if case .paired = await hub.pairingState() { return true }
                return false
            }, historyStatus: { try await hub.historyStatus() },
            managedHistoryKnown: { await hub.managedHistoryKnown() }, requiresRecoveryStatus: true,
            revalidateInterval: RouteTileStore.defaultRevalidateInterval)
    }

    init(
        hub: any HubTileFetching, directory: URL, limits: Limits, diskLimit: Int = RouteTileStore.defaultDiskLimit,
        partialRetry: TimeInterval = 5, backoff: TimeInterval = 60,
        clock: @escaping @Sendable () -> Date = { Date() },
        deletionState: @escaping @Sendable () async throws -> RouteTileDeletionState,
        pendingTracks: @escaping @Sendable () async throws -> (tracks: [DayTrack], deletionSequence: Int64) = { ([], 0) },
        isPaired: @escaping @Sendable () async -> Bool = { true },
        historyStatus: @escaping @Sendable () async throws -> HubHistoryStatus = { .legacy },
        managedHistoryKnown: @escaping @Sendable () async -> Bool = { false }, requiresRecoveryStatus: Bool = false,
        revalidateInterval: TimeInterval = 0, replyDeadline: Duration = .seconds(8)
    ) {
        self.state = Mutex(State(
            recovery: requiresRecoveryStatus ? .unverified : .legacy,
            recoveryVerified: !requiresRecoveryStatus))
        self.revalidateInterval = revalidateInterval
        self.replyDeadline = replyDeadline
        self.hub = hub
        self.directory = directory
        self.limits = limits
        self.diskLimit = diskLimit
        self.partialRetry = partialRetry
        self.backoff = backoff
        self.clock = clock
        self.deletionState = deletionState
        self.pendingTracks = pendingTracks
        self.isPaired = isPaired
        self.historyStatus = historyStatus
        self.managedHistoryKnown = managedHistoryKnown
        self.requiresRecoveryStatus = requiresRecoveryStatus
        Self.excludeFromBackup(directory)
    }

    /// Downloads in flight at once across every draw.
    static let maxDownloads = 4
    /// Keys the download queue holds; past it the least recently asked for go.
    static let queueLimit = 256
    /// A queued key not asked for again in this time is no longer drawn and is dropped.
    static let queueLifetime: TimeInterval = 5
    /// The tile asked for when the store has not heard from the hub's tile route since launch, so a hub
    /// without tiles is found before the map selects them.
    static let probeKey = RouteTileKey(z: RouteTileKey.minZoom, x: 0, y: 0)!
    /// Pending points read for the map at most: the newest, so an offline import of millions is never
    /// materialised for a draw.
    public static let defaultPendingLimit = 50_000

    /// The disk cache's default size cap, 200 MB.
    public static let defaultDiskLimit = 200 * 1_048_576

    /// The app's tile folder: `Library/Caches/route-tiles`, which the system never backs up.
    public static func defaultDirectory() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("route-tiles", isDirectory: true)
    }

    // MARK: RouteTileProviding

    public func cachedTile(_ key: RouteTileKey) -> RouteTile? {
        state.withLock { state in
            guard state.recoveryVerified, state.recovery.isVerified, var entry = state.memory[key] else { return nil }
            state.tick &+= 1
            entry.lastUse = state.tick
            state.memory[key] = entry
            return entry.tile
        }
    }

    public func refresh() async -> RouteTileRefresh {
        guard let deletions = await readDeletions() else { return await refreshWithoutDeletions() }
        let read = try? await pendingTracks()
        let pending = read?.tracks ?? []
        let paired = await isPaired()
        guard let check = await verifiedRecoveryStatus(paired: paired) else { return .none }
        let recovery = check.recovery
        installRecovery(recovery)
        if let reason = recovery.hold {
            return RouteTileRefresh(
                tilesAllowed: false, pending: pending, deletionSequence: read?.deletionSequence ?? 0,
                recovery: .held(reason))
        }
        // A reload is when the hub is tried again.
        state.withLock { $0.quietUntil = nil }
        var summary = paired ? await readSummary(at: recovery.position, after: check.contact) : nil
        let currentRecovery = state.withLock { $0.recovery }
        if let reason = currentRecovery.hold {
            return RouteTileRefresh(
                tilesAllowed: false, pending: pending, deletionSequence: read?.deletionSequence ?? 0,
                recovery: .held(reason))
        }
        // Interrupted while it asked for the summary: no answer, like an interrupted status read.
        guard !Task.isCancelled else { return .none }
        // The tiles that failed are tried again too (their waits keep growing); an interrupted reload leaves them be.
        let now = clock()
        state.withLock { state in
            for key in state.failed.keys { state.failed[key]?.retryAt = now }
        }
        revalidateIfDue(revision: summary?.revision)
        // A saved summary proves that the hub has tiles, so a slow hub is not waited for once more.
        if paired, check.contact != .slow || summary == nil { await probeTileRoute() }
        let afterProbe = state.withLock { $0.recovery }
        if let reason = afterProbe.hold {
            return RouteTileRefresh(
                tilesAllowed: false, pending: pending, deletionSequence: read?.deletionSequence ?? 0,
                recovery: .held(reason))
        }
        // The permission is decided on the deletions as they are after every wait above: a day deleted while the
        // summary or the probe was asked for has dropped the cache and the summary, and holds tiles back.
        guard let settled = await readDeletions() else { return await refreshWithoutDeletions() }
        if settled.fingerprint != deletions.fingerprint { summary = nil }
        let unsupported = state.withLock { $0.tilesUnsupported }
        let hasCache = state.withLock { !$0.memory.isEmpty } || (recovery.position == nil && countedDiskBytes() > 0)
        return RouteTileRefresh(
            tilesAllowed: paired && !settled.hasUnconfirmed && !unsupported,
            pending: settled.fingerprint == deletions.fingerprint ? pending : [], hasCache: hasCache,
            deletionSequence: read?.deletionSequence ?? 0, summary: summary, recovery: recovery)
    }

    /// The deletions could not be read: a managed history is held; otherwise, or when the read was only
    /// interrupted, there is no answer.
    private func refreshWithoutDeletions() async -> RouteTileRefresh {
        guard !Task.isCancelled, await recoveryWasManaged() else { return .none }
        holdForRecovery(.cannotVerify)
        return RouteTileRefresh(tilesAllowed: false, pending: [], recovery: .held(.cannotVerify))
    }

    public func trimMemory() {
        state.withLock { state in
            state.memory.removeAll()
            state.bytes = 0
        }
    }

    /// Drops every tile in memory and on disk; loads already running write nothing back.
    let diskWrites = NSLock()

    /// Waits for any disk write to finish and prevents late downloads writing into a fresh store's cache.
    public func stop() {
        diskWrites.withLock {
            state.withLock { state in
                state.stopped = true
                state.queue.removeAll()
            }
        }
    }

    public func clear() {
        // Memory first, under the lock, so no draw finds a dropped tile while the files go.
        state.withLock { state in
            state.epoch += 1
            state.memory.removeAll()
            state.failed.removeAll()
            state.bytes = 0
            state.diskBytes = 0
            state.clearingDisk += 1
        }
        defer { state.withLock { $0.clearingDisk -= 1 } }
        if let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "tile" { try? FileManager.default.removeItem(at: file) }
        }
    }

    /// Bytes and entries in memory, for tests.
    var memoryUsage: (bytes: Int, entries: Int) { state.withLock { ($0.bytes, $0.memory.count) } }

    /// Bytes of tile files on disk as the store counts them, for tests.
    var diskUsage: Int { countedDiskBytes() }

    private static func excludeFromBackup(_ directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
