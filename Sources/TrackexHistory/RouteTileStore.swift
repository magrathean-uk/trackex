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
/// partial again or fails, up to `backoff` and never inside it (`retryDate` tells the map when). The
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

    struct State {
        var memory: [RouteTileKey: Entry] = [:]
        var bytes = 0
        var tick: UInt64 = 0
        /// Bumped by every clear; a load that started before it writes nothing back.
        var epoch = 0
        /// Bumped by every refresh; a tile is revalidated once per generation.
        var generation = 0
        var inFlight: Set<RouteTileKey> = []
        var quietUntil: Date?
        var fingerprint: String?
        /// Bytes of tile files on disk; nil until first counted.
        var diskBytes: Int?
        var trimmingDisk = false
        /// Clears removing files right now: the disk is neither read nor written meanwhile.
        var clearingDisk = 0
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
    }

    let state = Mutex(State())
    let hub: any HubTileFetching
    let directory: URL
    private let limits: Limits
    let diskLimit: Int
    let partialRetry: TimeInterval
    let backoff: TimeInterval
    /// The least time between two revalidations of the tiles (0: every refresh whose summary moved).
    let revalidateInterval: TimeInterval
    let clock: @Sendable () -> Date
    let deletionState: @Sendable () async throws -> RouteTileDeletionState
    /// The pending tracks with the newest tombstone sequence read before their points (`RouteTileRefresh.deletionSequence`).
    private let pendingTracks: @Sendable () async throws -> (tracks: [DayTrack], deletionSequence: Int64)
    private let isPaired: @Sendable () async -> Bool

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
            }, revalidateInterval: RouteTileStore.defaultRevalidateInterval)
    }

    init(
        hub: any HubTileFetching, directory: URL, limits: Limits, diskLimit: Int = RouteTileStore.defaultDiskLimit,
        partialRetry: TimeInterval = 5, backoff: TimeInterval = 60,
        clock: @escaping @Sendable () -> Date = { Date() },
        deletionState: @escaping @Sendable () async throws -> RouteTileDeletionState,
        pendingTracks: @escaping @Sendable () async throws -> (tracks: [DayTrack], deletionSequence: Int64) = { ([], 0) },
        isPaired: @escaping @Sendable () async -> Bool = { true }, revalidateInterval: TimeInterval = 0
    ) {
        self.revalidateInterval = revalidateInterval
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
            guard var entry = state.memory[key] else { return nil }
            state.tick &+= 1
            entry.lastUse = state.tick
            state.memory[key] = entry
            return entry.tile
        }
    }

    public func refresh() async -> RouteTileRefresh {
        guard let deletions = await readDeletions() else { return .none }
        // A reload is when the hub is tried again.
        state.withLock { $0.quietUntil = nil }
        let read = try? await pendingTracks()
        let pending = read?.tracks ?? []
        let paired = await isPaired()
        var summary = paired ? await readSummary() : nil
        revalidateIfDue(revision: summary?.revision)
        if paired { await probeTileRoute() }
        // The permission is decided on the deletions as they are after every wait above: a day deleted while the
        // summary or the probe was asked for has dropped the cache and the summary, and holds tiles back.
        guard let settled = await readDeletions() else { return .none }
        if settled.fingerprint != deletions.fingerprint { summary = nil }
        let unsupported = state.withLock { $0.tilesUnsupported }
        let hasCache = countedDiskBytes() > 0 || state.withLock { !$0.memory.isEmpty }
        return RouteTileRefresh(
            tilesAllowed: paired && !settled.hasUnconfirmed && !unsupported,
            pending: settled.fingerprint == deletions.fingerprint ? pending : [], hasCache: hasCache,
            deletionSequence: read?.deletionSequence ?? 0, summary: summary)
    }

    public func trimMemory() {
        state.withLock { state in
            state.memory.removeAll()
            state.bytes = 0
        }
    }

    /// Drops every tile in memory and on disk; loads already running write nothing back.
    public func clear() {
        // Memory first, under the lock, so no draw finds a dropped tile while the files go.
        state.withLock { state in
            state.epoch += 1
            state.memory.removeAll()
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

    // MARK: Loading

    /// True when the drawn content of `key` changed (it came from disk or the hub sent a new tile).
    func loadOne(_ claim: Claim) async -> Bool {
        let (key, epoch, generation) = (claim.key, claim.epoch, claim.generation)
        defer {
            state.withLock { state in
                state.inFlight.remove(key)
                state.running -= 1
            }
        }
        if key == Self.probeKey, state.withLock({ $0.probeOnly }) { return await probeOnce(epoch: epoch) }
        var changed = false
        var etag = state.withLock { $0.memory[key]?.etag }
        if !state.withLock({ $0.memory[key] != nil }), let (tile, tag) = readDisk(key) {
            changed = insert(tile, etag: tag, checked: -1, epoch: epoch)
            etag = tag
        }
        let quiet = state.withLock { state in state.quietUntil.map { clock() < $0 } ?? false }
        guard !quiet else {
            postponePartial(key, epoch: epoch)
            return changed
        }
        do {
            let reply = try await hub.tile(key, ifNoneMatch: etag)
            markServed()
            switch reply {
            case .notModified:
                state.withLock { state in
                    if state.epoch == epoch, var entry = state.memory[key] {
                        entry.checked = generation
                        state.memory[key] = entry
                    }
                }
                touch(key)
            case let .fresh(payload, tag?):
                let tile = try RouteTilePayload.decode(payload, for: key)
                writeDisk(key, payload: payload, etag: tag, epoch: epoch)
                changed = insert(tile, etag: tag, checked: generation, epoch: epoch) || changed
            case let .fresh(payload, nil):
                // Partial: drawn, never kept as final; asked for again after a wait that doubles while the
                // hub keeps answering partial.
                let tile = try RouteTilePayload.decode(payload, for: key)
                changed = insertPartial(tile, checked: generation, epoch: epoch) || changed
            }
        } catch let HubError.rejected(status, _, _) where status == 404 || status == 400 {
            // A hub without tiles or payload v2: the next refresh turns tiles off; stop asking meanwhile.
            state.withLock { $0.tilesUnsupported = true }
            quieten(after: key, epoch: epoch)
        } catch HubError.unreachable, HubError.notPaired, HubError.unauthorized, HubError.pinMismatch {
            // Unreachable, unpaired or refused: serve the cache and stop asking until the next reload or
            // the backoff ends.
            quieten(after: key, epoch: epoch)
        } catch {
            // A 5xx or a malformed tile: keep what is cached; the next refresh tries again, and a partial
            // tile's retry waits longer.
            postponePartial(key, epoch: epoch)
        }
        return changed
    }

    /// Puts `tile` in memory unless a clear happened since the load began; evicts the least recently
    /// used tiles past the limits. True when it was stored and differs from what was there.
    func insert(
        _ tile: RouteTile, etag: String?, checked: Int, epoch: Int, retryAt: Date? = nil, retries: Int = 0
    ) -> Bool {
        state.withLock { state in
            guard state.epoch == epoch else { return false }
            let previous = state.memory[tile.key]
            state.tick &+= 1
            state.bytes += tile.cost - (previous?.tile.cost ?? 0)
            state.memory[tile.key] = Entry(
                tile: tile, etag: etag, checked: checked, lastUse: state.tick, retryAt: retryAt, retries: retries)
            Self.evict(&state, limits: limits, keeping: tile.key)
            return previous?.tile != tile
        }
    }

    private static func evict(_ state: inout State, limits: Limits, keeping key: RouteTileKey) {
        guard state.bytes > limits.bytes || state.memory.count > limits.entries else { return }
        // Oldest first; the tile just stored stays even when it alone is over the limit.
        for (victim, entry) in state.memory.sorted(by: { $0.value.lastUse < $1.value.lastUse }) where victim != key {
            guard state.bytes > limits.bytes || state.memory.count > limits.entries else { break }
            state.memory[victim] = nil
            state.bytes -= entry.tile.cost
        }
    }

    private static func excludeFromBackup(_ directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
