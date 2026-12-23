import Foundation

/// `GET /v1/tiles/{z}/{x}/{y}` (v1.1): the payload bytes, or `.notModified` for a matching `ETag`.
public protocol HubTileFetching: Sendable {
    func tile(_ key: RouteTileKey, ifNoneMatch: String?) async throws -> HubResult<Data>
    /// `GET /v1/tiles/summary` (`RouteTileSummary`): the body undecoded, or `.notModified` for a matching `ETag`.
    func tileSummary(ifNoneMatch: String?) async throws -> HubResult<Data>
}

extension HubTileFetching {
    /// A source without the summary answers as a hub built before it: 404.
    public func tileSummary(ifNoneMatch: String?) async throws -> HubResult<Data> {
        throw HubError.rejected(status: 404, code: "not_found", message: "")
    }
}

/// Why the map is withholding hub history while its recovery state is not safe to use.
public enum RouteTileRecoveryHold: Sendable, Hashable {
    case recoveryInProgress
    case historyChanged
    case cannotVerify

    public var mapCaption: String {
        switch self {
        case .recoveryInProgress: "The hub is holding history during recovery."
        case .historyChanged: "Hub history changed while the map was loading. Try again to verify it."
        case .cannotVerify: "Saved history is hidden because the hub recovery state could not be verified."
        }
    }

    public init(_ error: HubError) {
        switch error {
        case .server(status: 503, code: "history_unavailable"):
            self = .recoveryInProgress
        case .rejected(status: 409, code: "history_recovery_changed", message: _):
            self = .historyChanged
        default:
            self = .cannotVerify
        }
    }
}

/// Recovery state attached to one map refresh. Managed positions are scalar values so the refresh remains
/// hashable without making `HubRecoveryPosition` a cache type.
public enum RouteTileRecovery: Sendable, Hashable {
    case unverified
    case legacy
    case managed(identity: String, generation: UInt64, revision: UInt64)
    case held(RouteTileRecoveryHold)

    public var position: HubRecoveryPosition? {
        guard case let .managed(identity, generation, revision) = self else { return nil }
        return HubRecoveryPosition(identity: identity, generation: generation, revision: revision)
    }

    public var hold: RouteTileRecoveryHold? {
        guard case let .held(reason) = self else { return nil }
        return reason
    }

    /// The recovery boundary: a managed position without its revision. Uploads move the revision on every few
    /// seconds while recording; that is new history, which the summary's revalidation follows, so caches and drawn
    /// geometry are dropped only when the boundary changes (another identity or generation, a hold, legacy).
    public var boundary: RouteTileRecovery {
        guard case let .managed(identity, generation, _) = self else { return self }
        return .managed(identity: identity, generation: generation, revision: 0)
    }

    public var isVerified: Bool {
        switch self {
        case .legacy, .managed: true
        case .unverified, .held: false
        }
    }
}

/// The phone's deletions as the tile cache needs them: `fingerprint` changes whenever a deletion or
/// import undo is made or confirmed (the cache is then dropped), and `hasUnconfirmed` is true while a
/// day deletion or an undo has not been confirmed by the hub (its data may still be in the hub's
/// tiles, which cannot be scrubbed per day, so the map draws from the local history instead).
public struct RouteTileDeletionState: Sendable, Hashable {
    public var fingerprint: String
    public var hasUnconfirmed: Bool

    public init(fingerprint: String, hasUnconfirmed: Bool) {
        self.fingerprint = fingerprint
        self.hasUnconfirmed = hasUnconfirmed
    }
}

/// What a map refresh learns from the tile source.
public struct RouteTileRefresh: Sendable, Hashable {
    /// True when hub tiles may be drawn: no unconfirmed day deletion or undo, a paired hub, and the
    /// deletion state could be read.
    public var tilesAllowed: Bool
    /// The phone's points not uploaded yet, as one track per day, tombstones applied. Drawn on top of
    /// the tiles so nothing recorded is missing before its upload.
    public var pending: [DayTrack]
    /// True when the tile source holds tiles in memory or on disk, so the map can draw them while the hub
    /// cannot be reached.
    public var hasCache: Bool
    /// The newest local deletion (tombstone row id, store order) read before `pending`; 0 when none. A
    /// day deleted with a higher sequence is left out of `pending` by the map until the next refresh.
    public var deletionSequence: Int64
    /// The hub's tile summary (from the hub, or saved from it while the hub cannot be reached); nil from a hub
    /// without it. While it is known the map decides tile mode and fits the view from it, and reads no
    /// whole-history tracks while it draws from tiles.
    public var summary: RouteTileSummary?
    /// The exact recovery boundary admitted for this map refresh, or the reason history is being held.
    public var recovery: RouteTileRecovery

    public init(
        tilesAllowed: Bool, pending: [DayTrack], hasCache: Bool = false, deletionSequence: Int64 = 0,
        summary: RouteTileSummary? = nil, recovery: RouteTileRecovery = .legacy
    ) {
        self.recovery = recovery
        self.summary = summary
        self.deletionSequence = deletionSequence
        self.tilesAllowed = tilesAllowed
        self.pending = pending
        self.hasCache = hasCache
    }

    public static let none = RouteTileRefresh(tilesAllowed: false, pending: [], recovery: .unverified)
}

/// Route tiles for the all-time map. `cachedTile` is called from MapKit's drawing threads and must not
/// block; everything else is async.
public protocol RouteTileProviding: AnyObject, Sendable {
    /// The tile in memory, or nil.
    func cachedTile(_ key: RouteTileKey) -> RouteTile?
    /// Brings `keys` into memory (from disk, then the hub when it can be reached and the tile has not
    /// been checked since the last refresh); returns the keys whose area should be drawn again (their
    /// drawn content changed, or they were dropped from the download queue and are asked for again when
    /// next drawn).
    func load(_ keys: [RouteTileKey]) async -> [RouteTileKey]
    /// As `load(_:)`, but hands over each key to draw again as soon as it is known (a tile completing
    /// while other downloads of the same call still run is drawn at once), instead of all at the end.
    func load(_ keys: [RouteTileKey], onChange: @escaping @Sendable ([RouteTileKey]) -> Void) async
    /// Called on every map reload: drops the cache when the deletions changed, reads the hub's tile summary,
    /// marks every tile for one revalidation when the summary's revision moved (at most once a minute, and
    /// at most once a minute without a summary), and reports whether tiles may be drawn, what is pending
    /// upload and the summary.
    func refresh() async -> RouteTileRefresh
    /// The deletions alone, read before a reload asks the hub for the history: drops the cache when they
    /// changed; false when tiles must not be drawn (a deletion is unconfirmed or the state is unreadable).
    func checkDeletions() async -> Bool
    /// The days a hub tracks reply lists: when a day the cache was filled under is missing (deleted, maybe
    /// by another paired client), every tile in memory and on disk is dropped before this returns.
    func noteHubDays(_ days: Set<LocalDay>) async
    /// The earliest time a partial or failed tile among `keys` is asked for again; nil when all are complete. With
    /// no keys: when a held-back summary revision is applied and every tile is asked for again; nil when none is.
    func retryDate(for keys: [RouteTileKey]) -> Date?
    /// Empties the memory cache (memory warning, background).
    func trimMemory()
    /// Drops every hub-derived map cache after a recovery hold discovered by the track reader.
    func holdForRecovery(_ reason: RouteTileRecoveryHold)
    /// Reports a recovery hold found later by a tile request to the map model.
    func observeRecoveryHolds(_ observer: @escaping @Sendable (RouteTileRecoveryHold) -> Void)
}

extension RouteTileProviding {
    public func checkDeletions() async -> Bool { true }
    public func noteHubDays(_ days: Set<LocalDay>) async {}
    public func retryDate(for keys: [RouteTileKey]) -> Date? { nil }
    public func holdForRecovery(_ reason: RouteTileRecoveryHold) {}
    public func observeRecoveryHolds(_ observer: @escaping @Sendable (RouteTileRecoveryHold) -> Void) {}

    public func load(_ keys: [RouteTileKey], onChange: @escaping @Sendable ([RouteTileKey]) -> Void) async {
        let changed = await load(keys)
        if !changed.isEmpty { onChange(changed) }
    }
}
