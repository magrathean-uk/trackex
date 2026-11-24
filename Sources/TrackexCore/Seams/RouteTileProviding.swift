import Foundation

/// `GET /v1/tiles/{z}/{x}/{y}` (v1.1): the payload bytes, or `.notModified` for a matching `ETag`.
public protocol HubTileFetching: Sendable {
    func tile(_ key: RouteTileKey, ifNoneMatch: String?) async throws -> HubResult<Data>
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

    public init(tilesAllowed: Bool, pending: [DayTrack], hasCache: Bool = false) {
        self.tilesAllowed = tilesAllowed
        self.pending = pending
        self.hasCache = hasCache
    }

    public static let none = RouteTileRefresh(tilesAllowed: false, pending: [])
}

/// Route tiles for the all-time map. `cachedTile` is called from MapKit's drawing threads and must not
/// block; everything else is async.
public protocol RouteTileProviding: AnyObject, Sendable {
    /// The tile in memory, or nil.
    func cachedTile(_ key: RouteTileKey) -> RouteTile?
    /// Brings `keys` into memory (from disk, then the hub when it can be reached and the tile has not
    /// been checked since the last refresh); returns the keys whose drawn content changed.
    func load(_ keys: [RouteTileKey]) async -> [RouteTileKey]
    /// Called on every map reload: drops the cache when the deletions changed, marks every tile for one
    /// revalidation, and reports whether tiles may be drawn and what is pending upload.
    func refresh() async -> RouteTileRefresh
    /// Empties the memory cache (memory warning, background).
    func trimMemory()
}
