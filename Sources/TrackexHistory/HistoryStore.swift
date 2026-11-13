import Foundation
import TrackexCore
import TrackexStore

/// `HistoryReading` over the hub and the phone store (interfaces 4 and 8).
///
/// Each read requests every cursor page in order, sending the cached page's `ETag` as
/// `If-None-Match` when the cached page was requested with the same cursor; a 304 reuses that page.
/// The assembled reply is written to one JSON file per query under `cacheDirectory`. When the hub is
/// unreachable (no connection or a 5xx) the cached reply is returned with `origin == .cache`.
///
/// Tombstones are read after the hub has answered and applied to every page before it is cached
/// or returned, so a reply requested before a deletion and arriving after it shows nothing deleted;
/// cached replies are scrubbed again on every read, so a deletion made offline hides its data from
/// every cached view at once.
public actor HistoryStore: HistoryReading {
    private let hub: any HubAPI
    private let store: PhoneStore
    private let cache: HistoryDiskCache
    private let clock: @Sendable () -> Date

    /// Upper bound on pages per query, so a hub that keeps returning cursors cannot loop forever.
    static let maxPages = 10_000

    public init(
        hub: any HubAPI, store: PhoneStore, cacheDirectory: URL, clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.hub = hub
        self.store = store
        cache = HistoryDiskCache(directory: cacheDirectory)
        self.clock = clock
    }

    public func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        let hub = self.hub
        let fetch: PageFetch<DaySummaryRecord> = { cursor, tag in
            switch try await hub.days(from: start, to: end, cursor: cursor, ifNoneMatch: tag) {
            case .notModified: .notModified
            case let .fresh(page, etag): .fresh(Fetched(items: page.days.map(DaySummaryRecord.init), next: page.cursor), etag: etag)
            }
        }
        let (entry, origin) = try await read(.days(from: start, to: end), scrub: { $0.days($1) }, fetch: fetch)
        return HistoryValue(value: entry.items.map(\.value), origin: origin, fetchedAt: entry.fetchedAt)
    }

    public func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> {
        let hub = self.hub
        let fetch: PageFetch<Point> = { cursor, tag in
            switch try await hub.day(date, cursor: cursor, ifNoneMatch: tag) {
            case .notModified: .notModified
            case let .fresh(page, etag): .fresh(Fetched(items: page.points, next: page.cursor), etag: etag)
            }
        }
        let (entry, origin) = try await read(.day(date), scrubAll: { $0.detail($1) }, fetch: fetch)
        let scrub = TombstoneScrub(tombstones: try await store.historyTombstones())
        let pending = scrub.pending(try await store.pendingPoints().filter { $0.day == date })
        return HistoryValue(
            value: DayDetail(date: date, points: Self.merge(entry.items, pending: pending)),
            origin: origin, fetchedAt: entry.fetchedAt)
    }

    public func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        let hub = self.hub
        let key = CacheKey(period: period, level: level)
        let fetch: PageFetch<DayTrackRecord> = { cursor, tag in
            switch try await hub.tracks(period: period, level: level, cursor: cursor, ifNoneMatch: tag) {
            case .notModified: .notModified
            case let .fresh(page, etag): .fresh(Fetched(items: page.days.map(DayTrackRecord.init), next: page.cursor), etag: etag)
            }
        }
        let (entry, origin) = try await read(key, scrub: { $0.tracks($1) }, fetch: fetch)
        return HistoryValue(
            value: TrackSet(period: period, level: level, days: entry.items.map(\.value)),
            origin: origin, fetchedAt: entry.fetchedAt)
    }

    /// The stored zones, then every area tombstone's circle.
    public func clipCircles() async throws -> [ZoneCircle] {
        let zones = try await store.zoneStore.zones().map(\.circle)
        let areas = try await store.historyTombstones().compactMap { tombstone -> ZoneCircle? in
            if case let .area(circle) = tombstone.target { return circle }
            return nil
        }
        return zones + areas
    }

    /// Clears the `ETag` of every cached query the deletion can have changed, so the next read
    /// refetches each of its pages; until then the cached items, scrubbed, remain the offline fallback.
    public func invalidate(after target: DeletionTarget) async {
        for key in cache.keys() where key.isAffected(by: target) {
            switch key {
            case .days: cache.forgetTags(key, as: DaySummaryRecord.self)
            case .day: cache.forgetTags(key, as: Point.self)
            case .tracks: cache.forgetTags(key, as: DayTrackRecord.self)
            }
        }
    }

    // MARK: Fetch, cache and fallback

    struct Fetched<Item: Sendable>: Sendable {
        var items: [Item]
        var next: String?
    }

    typealias PageFetch<Item: Sendable> = @Sendable (_ cursor: String?, _ ifNoneMatch: String?) async throws
        -> HubResult<Fetched<Item>>

    private func read<Item>(
        _ key: CacheKey, scrub: @escaping (TombstoneScrub, PageRecord<Item>) -> PageRecord<Item>,
        fetch: PageFetch<Item>
    ) async throws -> (CacheEntry<Item>, HistoryOrigin) {
        try await read(key, scrubAll: { scrubber, pages in pages.map { scrub(scrubber, $0) } }, fetch: fetch)
    }

    private func read<Item>(
        _ key: CacheKey, scrubAll: (TombstoneScrub, [PageRecord<Item>]) -> [PageRecord<Item>],
        fetch: PageFetch<Item>
    ) async throws -> (CacheEntry<Item>, HistoryOrigin) {
        let cached: CacheEntry<Item>? = cache.load(key)
        var entry: CacheEntry<Item>
        let origin: HistoryOrigin
        do {
            let pages = try await fetchAll(cached: cached?.pages ?? [], fetch: fetch)
            entry = CacheEntry(key: key, fetchedAt: clock(), pages: pages)
            origin = .hub
        } catch let error as HubError where Self.isUnreachable(error) {
            guard let cached else { throw error }
            entry = cached
            origin = .cache
        }
        // Read after the reply arrived, so a deletion made while the request was out still applies.
        let scrubber = TombstoneScrub(tombstones: try await store.historyTombstones())
        entry.pages = scrubAll(scrubber, entry.pages)
        cache.save(entry)
        return (entry, origin)
    }

    /// Requests every page in cursor order. A 400 `invalid_cursor` after the first page (the hub's
    /// data changed between pages) restarts once from the first page without cached tags.
    private func fetchAll<Item>(
        cached: [PageRecord<Item>], fetch: PageFetch<Item>, mayRestart: Bool = true
    ) async throws -> [PageRecord<Item>] {
        var pages: [PageRecord<Item>] = []
        var cursor: String?
        repeat {
            guard pages.count < Self.maxPages else { throw HubError.malformedReply }
            let index = pages.count
            let prior = index < cached.count && cached[index].cursor == cursor ? cached[index] : nil
            let requestedAt = clock()
            let result: HubResult<Fetched<Item>>
            do {
                result = try await fetch(cursor, prior?.etag)
            } catch HubError.rejected(status: 400, code: "invalid_cursor", message: _) where cursor != nil && mayRestart {
                return try await fetchAll(cached: [], fetch: fetch, mayRestart: false)
            }
            switch result {
            case .notModified:
                // A 304 to a request without a tag is not a valid reply.
                guard var page = prior, page.etag != nil else { throw HubError.malformedReply }
                // The hub confirmed the cached page is its current state at this request.
                page.requestedAt = requestedAt
                pages.append(page)
            case let .fresh(fetched, etag):
                pages.append(PageRecord(cursor: cursor, etag: etag, requestedAt: requestedAt, items: fetched.items, next: fetched.next))
            }
            cursor = pages[index].next
        } while cursor != nil
        return pages
    }

    static func isUnreachable(_ error: HubError) -> Bool {
        switch error {
        case .unreachable, .server: true
        default: false
        }
    }

    /// Hub points in reply order, plus pending points the hub does not have yet (by timestamp and
    /// source), placed in interface 3 rule 2 order: timestamp, then source priority.
    static func merge(_ hubPoints: [Point], pending: [Point]) -> [Point] {
        struct Key: Hashable { let ms: Int64; let source: PointSource }
        func key(_ p: Point) -> Key { Key(ms: Int64((p.timestamp.timeIntervalSince1970 * 1000).rounded()), source: p.source) }
        let known = Set(hubPoints.map(key))
        let extra = pending.filter { !known.contains(key($0)) }
        guard !extra.isEmpty else { return hubPoints }
        return (hubPoints + extra).sorted { a, b in
            a.timestamp != b.timestamp ? a.timestamp < b.timestamp : a.source.priority < b.source.priority
        }
    }
}
