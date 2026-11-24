import Foundation
import TrackexCore
import TrackexStore

/// `HistoryReading` over the hub and the phone store (interfaces 4 and 8).
///
/// Each read requests every cursor page in order, sending the cached page's `ETag` as
/// `If-None-Match` when the cached page was requested with the same cursor; a 304 reuses that page.
/// The assembled reply is written to one JSON file per query under `cacheDirectory`. When the hub is
/// unreachable, failing (5xx), refusing the pairing (401) or presenting a changed certificate, the
/// cached reply is returned with `origin == .cache`; the same when the pairing is gone. When a
/// cached reply exists the hub is given `cacheDeadline` to send its first reply; past it, with
/// nothing received, the cached reply is returned (cause `.slow`) and the request is cancelled, so an unreachable
/// hub never keeps the owner waiting for a request timeout. Once the first page has arrived the
/// read waits for the rest, so a refresh that needs many pages still completes and updates the cache.
///
/// Tombstones are read after the hub has answered and applied to every page before it is cached
/// or returned, so a reply requested before a deletion and arriving after it shows nothing deleted;
/// cached replies are scrubbed again on every read, so a deletion made offline hides its data from
/// every cached view at once.
public actor HistoryStore: HistoryReading {
    private let hub: any HubAPI
    let store: PhoneStore
    let cache: HistoryDiskCache
    private let clock: @Sendable () -> Date
    private let cacheDeadline: Duration

    /// Why the most recent read was served from the cache; nil when it came from the hub. `HistoryValue`
    /// carries only the origin, so a caller that holds the store reads the cause here after a read.
    public private(set) var lastCacheCause: HistoryCacheCause?

    /// Upper bound on pages per query, so a hub that keeps returning cursors cannot loop forever.
    static let maxPages = 10_000

    public init(
        hub: any HubAPI, store: PhoneStore, cacheDirectory: URL, clock: @escaping @Sendable () -> Date = { Date() },
        cacheDeadline: Duration = .seconds(8)
    ) {
        self.cacheDeadline = cacheDeadline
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
        let (entry, served) = try await read(.days(from: start, to: end), scrub: { $0.days($1) }, fetch: fetch)
        let summaries = try await summariesMarkedForAreas(entry)
        return HistoryValue(
            value: summaries, origin: served.origin, fetchedAt: entry.fetchedAt, cacheCause: served.cause,
            deletionSequence: served.deletionSequence)
    }

    public func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> {
        let hub = self.hub
        let fetch: PageFetch<Point> = { cursor, tag in
            switch try await hub.day(date, cursor: cursor, ifNoneMatch: tag) {
            case .notModified: .notModified
            case let .fresh(page, etag): .fresh(Fetched(items: page.points, next: page.cursor), etag: etag)
            }
        }
        // Read before the request too: a batch the hub acknowledges while this read is out can be missing from a
        // reply built before its ingest and has left the outbox by the time the request ends.
        let early = try await store.pendingPoints(on: date)
        let items: [Point]
        let served: Served
        let fetchedAt: Date
        var offline: HubError?
        do {
            let (entry, hubServed) = try await read(.day(date), undoneOn: date, scrubAll: { $0.detail($1) }, fetch: fetch)
            (items, served, fetchedAt) = (entry.items, hubServed, entry.fetchedAt)
        } catch let error as HubError where Self.isServedFromCache(error) {
            // No cached reply and no hub: the phone's own points still show, marked partial.
            (items, served, fetchedAt, offline) = ([], Served(origin: .cache, cause: Self.cacheCause(error)), clock(), error)
            lastCacheCause = served.cause
        }
        let scrub = TombstoneScrub(tombstones: try await store.historyTombstones())
        let late = try await store.pendingPoints(on: date)
        let undone = try await store.historyUndoneKeys(on: date)
        let pending = scrub.pending(Self.pendingUnion(early: early, late: late, undone: undone))
        let points = Self.dayPoints(hub: items, pending: pending, undone: undone)
        // With nothing of its own to show either, the day stays the hub's error.
        if let offline, points.isEmpty { throw offline }
        return HistoryValue(
            value: DayDetail(date: date, points: points),
            origin: served.origin, fetchedAt: fetchedAt, cacheCause: served.cause, partial: offline != nil,
            deletionSequence: served.deletionSequence)
    }

    /// The points pending after the read, plus those pending before it that have left the outbox since (uploaded
    /// during the read), except any an import undo removed meanwhile. Each key once.
    static func pendingUnion(early: [Point], late: [Point], undone: [HistoryUndoneKey]) -> [Point] {
        struct Key: Hashable { let ms: Int64; let source: PointSource }
        let lateKeys = Set(late.map { Key(ms: $0.milliseconds, source: $0.source) })
        let undoneKeys = Set(undone.map { Key(ms: $0.milliseconds, source: $0.source) })
        let gone = early.filter { point in
            let key = Key(ms: point.milliseconds, source: point.source)
            return !lateKeys.contains(key) && !undoneKeys.contains(key)
        }
        return gone + late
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
        let (entry, served) = try await read(key, scrub: { $0.tracks($1) }, fetch: fetch)
        return HistoryValue(
            value: TrackSet(period: period, level: level, days: entry.items.map(\.value)),
            origin: served.origin, fetchedAt: entry.fetchedAt, cacheCause: served.cause,
            deletionSequence: served.deletionSequence)
    }

    /// The stored zones. Area tombstones are not among them: every history value already has them applied up to
    /// their `deleted_at` (`TombstoneScrub`), views apply them to values kept from before (`purgedAreas`), and a
    /// route recorded later through a deleted area whose zone was removed is drawn and exported (#75).
    public func clipCircles() async throws -> [ZoneCircle] {
        try await store.zoneStore.zones().map(\.circle)
    }

    /// Every area tombstone with its `deleted_at` and the hub's confirmation time, for views that keep a value
    /// read before it (the map's loaded levels, a day's points, an export).
    public func purgedAreas() async throws -> [PurgedArea] {
        try await store.historyTombstones().compactMap { tombstone in
            guard case let .area(circle) = tombstone.target else { return nil }
            return PurgedArea(circle: circle, deletedAt: tombstone.deletedAt, confirmedAt: tombstone.confirmedAt)
        }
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

    /// Where a read came from and, when from the cache, why.
    struct Served {
        var origin: HistoryOrigin
        var cause: HistoryCacheCause?
        /// The newest tombstone sequence the value was scrubbed with.
        var deletionSequence: Int64 = 0
    }

    typealias PageFetch<Item: Sendable> = @Sendable (_ cursor: String?, _ ifNoneMatch: String?) async throws
        -> HubResult<Fetched<Item>>

    private func read<Item>(
        _ key: CacheKey, scrub: @escaping (TombstoneScrub, PageRecord<Item>) -> PageRecord<Item>,
        fetch: @escaping PageFetch<Item>
    ) async throws -> (CacheEntry<Item>, Served) {
        try await read(key, scrubAll: { scrubber, pages in pages.map { scrub(scrubber, $0) } }, fetch: fetch)
    }

    private func read<Item>(
        _ key: CacheKey, undoneOn day: LocalDay? = nil, scrubAll: (TombstoneScrub, [PageRecord<Item>]) -> [PageRecord<Item>],
        fetch: @escaping PageFetch<Item>
    ) async throws -> (CacheEntry<Item>, Served) {
        let cached: CacheEntry<Item>? = cache.load(key)
        var entry: CacheEntry<Item>
        let origin: HistoryOrigin
        var cause: HistoryCacheCause?
        do {
            if let cached {
                // Task-local, so it follows this read's requests only: an upload's connection never marks it.
                let reach = HubReach()
                let fetched = try await HubReach.$current.withValue(reach) {
                    try await fetchAllRacing(cached: cached.pages, fetch: fetch, within: cacheDeadline)
                }
                if let pages = fetched {
                    entry = CacheEntry(key: key, fetchedAt: clock(), pages: pages)
                    origin = .hub
                } else {
                    entry = cached
                    origin = .cache
                    // Slow only when this read's own connection was verified; a silent network failure
                    // that outlasts the deadline stays "offline".
                    cause = reach.hasReached ? .slow : .unreachable
                }
            } else {
                let pages = try await fetchAll(cached: [], fetch: fetch)
                entry = CacheEntry(key: key, fetchedAt: clock(), pages: pages)
                origin = .hub
            }
        } catch let error as HubError where Self.isServedFromCache(error) {
            guard let cached else { throw error }
            entry = cached
            origin = .cache
            cause = Self.cacheCause(error)
        }
        lastCacheCause = cause
        // Read after the reply arrived, so a deletion made while the request was out still applies.
        let tombstones = try await store.historyTombstones()
        // A fallback is whatever is cached now, not the copy loaded before the request: an overlapping read of
        // the same query may have saved a newer reply meanwhile. No suspension between this load and the save.
        if origin == .cache, let current: CacheEntry<Item> = cache.load(key) { entry = current }
        entry.pages = scrubAll(TombstoneScrub(tombstones: tombstones), entry.pages)
        cache.save(entry)
        // Undone import keys (DEC-060) are applied to what is served, not to the cache: once the hub has
        // confirmed the undo, a point it kept for another import must show again, also after a 304.
        if let day {
            let undone = try await store.historyUndoneKeys(on: day)
            if !undone.isEmpty { entry.pages = scrubAll(TombstoneScrub(tombstones: tombstones, undone: undone), entry.pages) }
        }
        let sequence = tombstones.map(\.sequence).max() ?? 0
        return (entry, Served(origin: origin, cause: cause, deletionSequence: sequence))
    }

    /// `fetchAll` with `deadline` bounding only the wait for the first reply: nil when it passes with
    /// nothing received, after cancelling the request, so no fetch outlives the call. Once a page has
    /// arrived the deadline no longer applies and the rest is awaited. Cancelling the caller cancels both.
    private func fetchAllRacing<Item>(
        cached: [PageRecord<Item>], fetch: @escaping PageFetch<Item>, within deadline: Duration
    ) async throws -> [PageRecord<Item>]? {
        let reply = FirstReply()
        return try await withThrowingTaskGroup(of: [PageRecord<Item>]?.self) { group in
            group.addTask { try await self.fetchAll(cached: cached, fetch: fetch, reply: reply) }
            group.addTask {
                try await Task.sleep(for: deadline)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { return nil }
            if let pages = first { return pages }
            // The deadline passed: give up only while nothing has been received.
            guard await reply.arrived, let rest = try await group.next() else { return nil }
            return rest
        }
    }

    /// Set once the first page of a read has arrived.
    private actor FirstReply {
        private(set) var arrived = false
        func mark() { arrived = true }
    }

    /// Requests every page in cursor order. A 400 `invalid_cursor` after the first page (the hub's
    /// data changed between pages) restarts once from the first page without cached tags.
    private func fetchAll<Item>(
        cached: [PageRecord<Item>], fetch: PageFetch<Item>, mayRestart: Bool = true, reply: FirstReply? = nil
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
                return try await fetchAll(cached: [], fetch: fetch, mayRestart: false, reply: reply)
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
            if index == 0 { await reply?.mark() }
            cursor = pages[index].next
        } while cursor != nil
        return pages
    }

    /// Errors after which the cached reply is still the best answer: no connection, a failing hub,
    /// a revoked, expired or removed pairing and a changed certificate. Refusals (4xx) and replies that do
    /// not match their schema are real errors.
    static func isServedFromCache(_ error: HubError) -> Bool {
        switch error {
        case .unreachable, .server, .unauthorized, .pinMismatch, .notPaired: true
        default: false
        }
    }

    static func cacheCause(_ error: HubError) -> HistoryCacheCause {
        switch error {
        case .unauthorized: .unauthorized
        case .pinMismatch: .pinMismatch
        case .notPaired: .notPaired
        default: .unreachable
        }
    }
}

// MARK: Day detail merge

extension HistoryStore {
    /// Day detail from hub, cached and pending points with breaks across undone keys (DEC-060). A hub
    /// `break_before` that an undone key between that point and its previous hub point of the same source
    /// may explain is cleared first and derived again on the merged sequence, so a hub break derived from a
    /// tombstone moves to the first point after the gap when a pending point now sits inside it.
    static func dayPoints(hub: [Point], pending: [Point], undone: [HistoryUndoneKey]) -> [Point] {
        let gaps = UndoneGaps(undone)
        guard !gaps.isEmpty else { return merge(hub, pending: pending) }
        var previous: [PointSource: Int64] = [:]
        let cleared = hub.map { point in
            var point = point
            let now = point.milliseconds
            if point.breakBefore, let before = previous[point.source], gaps.between(point.source, before, now) {
                point.breakBefore = false
            }
            previous[point.source] = now
            return point
        }
        return breakAcrossUndone(merge(cleared, pending: pending), gaps: gaps)
    }

    /// Sets `break_before` on a point when a key an import undo removed (DEC-060) lies strictly between it
    /// and the previous point of its source, so no line is drawn or counted across the undone span. Derived
    /// after cached, fresh and pending points are merged, so the rule holds whichever of them arrived first.
    static func breakAcrossUndone(_ points: [Point], undone: [HistoryUndoneKey]) -> [Point] {
        breakAcrossUndone(points, gaps: UndoneGaps(undone))
    }

    private static func breakAcrossUndone(_ points: [Point], gaps: UndoneGaps) -> [Point] {
        guard !gaps.isEmpty else { return points }
        var previous: [PointSource: Int64] = [:]
        return points.map { point in
            var point = point
            let now = point.milliseconds
            if !point.breakBefore, let before = previous[point.source], gaps.between(point.source, before, now) {
                point.breakBefore = true
            }
            previous[point.source] = now
            return point
        }
    }

    /// Undone keys per source, ascending.
    struct UndoneGaps {
        private var keys: [PointSource: [Int64]] = [:]

        init(_ undone: [HistoryUndoneKey]) {
            for key in undone { keys[key.source, default: []].append(key.milliseconds) }
            for source in keys.keys { keys[source]!.sort() }
        }

        var isEmpty: Bool { keys.isEmpty }

        /// Whether an undone key of `source` lies strictly between `after` and `before`.
        func between(_ source: PointSource, _ after: Int64, _ before: Int64) -> Bool {
            guard let times = keys[source] else { return false }
            // First key after `after` (binary search); true when it is also before `before`.
            var low = 0
            var high = times.count
            while low < high {
                let mid = (low + high) / 2
                if times[mid] <= after { low = mid + 1 } else { high = mid }
            }
            return low < times.count && times[low] < before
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

private extension Point {
    var milliseconds: Int64 { Int64((timestamp.timeIntervalSince1970 * 1000).rounded()) }
}
