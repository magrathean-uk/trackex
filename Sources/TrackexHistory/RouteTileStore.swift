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
/// A tile in memory is drawn at once. After each `refresh` (every map reload) a tile is revalidated
/// once with `If-None-Match`; a 304 keeps it, a 200 replaces it on disk and in memory. A partial tile (the
/// hub still warming a day: no `ETag`, `Cache-Control: no-store`) is drawn from memory only, never written
/// to disk, and asked for again on the next view after `partialRetry`. The disk cache holds at most
/// `diskLimit` bytes; past it the least recently used files (by modification date, touched on every disk
/// read and 304) go first. No request is
/// sent while the hub is unreachable (for `backoff` after a failed request) or not paired; then only
/// cached tiles are served. The cache is dropped whenever the phone's deletions change (a day, an area,
/// an import undo, or the hub confirming one), and tiles are not allowed while a day deletion or undo is
/// unconfirmed, so a deleted day never shows from a tile.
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
    }

    /// A key a load took over, with the epoch and generation it started in.
    private struct Claim {
        var key: RouteTileKey
        var epoch: Int
        var generation: Int
    }

    let state = Mutex(State())
    private let hub: any HubTileFetching
    let directory: URL
    private let limits: Limits
    let diskLimit: Int
    private let partialRetry: TimeInterval
    private let backoff: TimeInterval
    let clock: @Sendable () -> Date
    private let deletionState: @Sendable () async throws -> RouteTileDeletionState
    private let pendingPoints: @Sendable () async throws -> [Point]
    private let isPaired: @Sendable () async -> Bool

    /// Tiles from `tiles`, cached in `directory` (a folder under Caches, never backed up), following the
    /// deletions and pending points of `store` and the pairing of `hub` (the same `HubClient` in the app).
    public convenience init(
        tiles: any HubTileFetching, hub: any HubAPI, store: PhoneStore, directory: URL, limits: Limits = .forDevice()
    ) {
        self.init(
            hub: tiles, directory: directory, limits: limits,
            deletionState: { try await store.routeTileDeletionState() },
            pendingPoints: {
                let scrub = TombstoneScrub(tombstones: try await store.historyTombstones())
                return scrub.pending(try await store.pendingPoints())
            },
            isPaired: {
                if case .paired = await hub.pairingState() { return true }
                return false
            })
    }

    init(
        hub: any HubTileFetching, directory: URL, limits: Limits, diskLimit: Int = RouteTileStore.defaultDiskLimit,
        partialRetry: TimeInterval = 5, backoff: TimeInterval = 60,
        clock: @escaping @Sendable () -> Date = { Date() },
        deletionState: @escaping @Sendable () async throws -> RouteTileDeletionState,
        pendingPoints: @escaping @Sendable () async throws -> [Point] = { [] },
        isPaired: @escaping @Sendable () async -> Bool = { true }
    ) {
        self.hub = hub
        self.directory = directory
        self.limits = limits
        self.diskLimit = diskLimit
        self.partialRetry = partialRetry
        self.backoff = backoff
        self.clock = clock
        self.deletionState = deletionState
        self.pendingPoints = pendingPoints
        self.isPaired = isPaired
        Self.excludeFromBackup(directory)
    }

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

    public func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] {
        let claimed: [Claim] = state.withLock { state in
            var claimed: [Claim] = []
            let now = clock()
            for key in Set(keys).sorted() where !state.inFlight.contains(key) {
                if let entry = state.memory[key], entry.checked == state.generation,
                   entry.retryAt.map({ now < $0 }) ?? true { continue }
                state.inFlight.insert(key)
                claimed.append(Claim(key: key, epoch: state.epoch, generation: state.generation))
            }
            return claimed
        }
        guard !claimed.isEmpty else { return [] }
        var changed: [RouteTileKey] = []
        // At most four requests at once, so a zoom-out does not open dozens of pinned connections.
        for chunk in stride(from: 0, to: claimed.count, by: 4).map({ Array(claimed[$0..<min($0 + 4, claimed.count)]) }) {
            await withTaskGroup(of: RouteTileKey?.self) { group in
                for claim in chunk {
                    group.addTask {
                        await self.loadOne(claim.key, epoch: claim.epoch, generation: claim.generation) ? claim.key : nil
                    }
                }
                for await key in group { if let key { changed.append(key) } }
            }
        }
        return changed
    }

    public func refresh() async -> RouteTileRefresh {
        let deletions: RouteTileDeletionState
        do {
            deletions = try await deletionState()
        } catch {
            return .none
        }
        if knownFingerprint() != deletions.fingerprint {
            clear()
            writeFingerprint(deletions.fingerprint)
        }
        state.withLock { state in
            state.generation += 1
            // A reload is when the hub is tried again.
            state.quietUntil = nil
        }
        let pending = (try? await pendingPoints()).map(PendingTracks.days(from:)) ?? []
        let paired = await isPaired()
        let diskBytes = countedDiskBytes()
        let hasCache = diskBytes > 0 || state.withLock { !$0.memory.isEmpty }
        return RouteTileRefresh(tilesAllowed: paired && !deletions.hasUnconfirmed, pending: pending, hasCache: hasCache)
    }

    public func trimMemory() {
        state.withLock { state in
            state.memory.removeAll()
            state.bytes = 0
        }
    }

    /// Drops every tile in memory and on disk; loads already running write nothing back.
    public func clear() {
        state.withLock { state in
            state.epoch += 1
            state.memory.removeAll()
            state.bytes = 0
            state.diskBytes = 0
        }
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
    private func loadOne(_ key: RouteTileKey, epoch: Int, generation: Int) async -> Bool {
        defer { _ = state.withLock { $0.inFlight.remove(key) } }
        var changed = false
        var etag = state.withLock { $0.memory[key]?.etag }
        if !state.withLock({ $0.memory[key] != nil }), let (tile, tag) = readDisk(key) {
            changed = insert(tile, etag: tag, checked: -1, epoch: epoch)
            etag = tag
        }
        let quiet = state.withLock { state in state.quietUntil.map { clock() < $0 } ?? false }
        guard !quiet else { return changed }
        do {
            switch try await hub.tile(key, ifNoneMatch: etag) {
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
                // Partial: drawn, never kept as final; the next view after `partialRetry` asks again.
                let tile = try RouteTilePayload.decode(payload, for: key)
                let retryAt = clock().addingTimeInterval(partialRetry)
                changed = insert(tile, etag: nil, checked: generation, epoch: epoch, retryAt: retryAt) || changed
            }
        } catch HubError.unreachable, HubError.notPaired, HubError.unauthorized, HubError.pinMismatch {
            // Unreachable, unpaired or refused: serve the cache and stop asking until the next reload or
            // the backoff ends.
            let until = clock().addingTimeInterval(backoff)
            state.withLock { $0.quietUntil = until }
        } catch {
            // A 5xx or a malformed tile: keep what is cached; the next refresh tries again.
        }
        return changed
    }

    /// Puts `tile` in memory unless a clear happened since the load began; evicts the least recently
    /// used tiles past the limits. True when it was stored and differs from what was there.
    private func insert(_ tile: RouteTile, etag: String?, checked: Int, epoch: Int, retryAt: Date? = nil) -> Bool {
        state.withLock { state in
            guard state.epoch == epoch else { return false }
            let previous = state.memory[tile.key]
            state.tick &+= 1
            state.bytes += tile.cost - (previous?.tile.cost ?? 0)
            state.memory[tile.key] = Entry(tile: tile, etag: etag, checked: checked, lastUse: state.tick, retryAt: retryAt)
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

    private var fingerprintFile: URL { directory.appendingPathComponent("deletions.txt") }

    private func knownFingerprint() -> String? {
        if let known = state.withLock({ $0.fingerprint }) { return known }
        let stored = (try? Data(contentsOf: fingerprintFile)).flatMap { String(data: $0, encoding: .utf8) }
        state.withLock { $0.fingerprint = stored }
        return stored
    }

    private func writeFingerprint(_ fingerprint: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? Data(fingerprint.utf8).write(to: fingerprintFile, options: .atomic)
        state.withLock { $0.fingerprint = fingerprint }
    }

    private static func excludeFromBackup(_ directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}

/// The phone's points not uploaded yet as day tracks for the map: one line per run of points, broken
/// where the source changes, the gap is over five minutes or the jump is over 5 km (the hub's longest
/// drawn segment).
enum PendingTracks {
    static let maxGapSeconds: TimeInterval = 300
    static let maxJumpMetres: Double = 5_000

    static func days(from points: [Point]) -> [DayTrack] {
        let byDay = Dictionary(grouping: points, by: \.day)
        return byDay.keys.sorted().map { day in
            let sorted = byDay[day, default: []].sorted { $0.timestamp < $1.timestamp }
            var lines: [TrackLine] = []
            var run: [Point] = []
            func close() {
                if run.count >= 2 {
                    let speeds = run.compactMap { DisplayedPoints.plausibleSpeed(of: $0) }
                    lines.append(TrackLine(
                        coordinates: run.map(\.coordinate), source: run[0].source,
                        meanSpeed: speeds.isEmpty ? nil : speeds.reduce(0, +) / Double(speeds.count), visits: 1))
                }
                run = []
            }
            for point in sorted {
                if let last = run.last,
                   last.source != point.source || point.timestamp.timeIntervalSince(last.timestamp) > maxGapSeconds
                    || last.distance(to: point) > maxJumpMetres {
                    close()
                }
                run.append(point)
            }
            close()
            return DayTrack(date: day, lines: lines)
        }
        .filter { !$0.lines.isEmpty }
    }
}
