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
    let hub: any HubAPI
    let store: PhoneStore
    let cache: HistoryDiskCache
    private let clock: @Sendable () -> Date
    private let cacheDeadline: Duration
    private var readOrder = HistoryCacheReadOrder()
    private var stopped = false

    /// Why the most recent read was served from the cache; nil when it came from the hub. `HistoryValue`
    /// carries only the origin, so a caller that holds the store reads the cause here after a read.
    public private(set) var lastCacheCause: HistoryCacheCause?

    /// Upper bound on pages per query, so a hub that keeps returning cursors cannot loop forever.
    static let maxPages = 10_000

    /// Restarts of a managed read's paging after the hub refused a cursor continuation because an upload moved
    /// its revision on between two pages.
    static let maxContinuationRestarts = 3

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
        } catch let error as HubError where error.holdsRecoveredHistory || Self.isServedFromCache(error) {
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
        struct Key: Hashable { let ms: Int64; let source: PointSource; let install: String? }
        func key(_ point: Point) -> Key {
            Key(ms: point.milliseconds, source: point.source, install: point.source == .watch ? point.uploadDeviceID : nil)
        }
        let lateKeys = Set(late.map(key))
        let undoneKeys = Set(undone.map { Key(ms: $0.milliseconds, source: $0.source, install: nil) })
        let gone = early.filter { point in
            let localKey = key(point)
            let undoKey = Key(ms: point.milliseconds, source: point.source, install: nil)
            return !lateKeys.contains(localKey) && !undoneKeys.contains(undoKey)
        }
        return gone + late
    }

    public func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        let hub = self.hub
        let key = CacheKey(period: period, level: level)
        let fetch: PageFetch<DayTrackRecord> = { cursor, tag in
            switch try await hub.tracks(period: period, level: level, cursor: cursor, ifNoneMatch: tag) {
            case .notModified: .notModified
            case let .fresh(page, etag):
                .fresh(Fetched(items: page.days.map(DayTrackRecord.init), next: page.cursor, partial: page.partial), etag: etag)
            }
        }
        let (entry, served) = try await read(key, scrub: { $0.tracks($1) }, fetch: fetch)
        var (days, dayFetchedAt) = (entry.items.map(\.value), [LocalDay: Date]())
        if served.incomplete && !served.managed { (days, dayFetchedAt) = try await filledFromSaved(days, key: key) }
        return HistoryValue(
            value: TrackSet(period: period, level: level, days: days),
            origin: served.origin, fetchedAt: entry.fetchedAt, cacheCause: served.cause,
            deletionSequence: served.deletionSequence, incomplete: served.incomplete, dayFetchedAt: dayFetchedAt)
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
        Self.areas(try await store.historyTombstones())
    }

    public func stop() { stopped = true }
    /// Clears the `ETag` of every cached query the deletion can have changed, so the next read
    /// refetches each of its pages; until then the cached items, scrubbed, remain the offline fallback.
    public func invalidate(after target: DeletionTarget) async {
        guard !stopped else { return }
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
        /// The hub left out part of the answer (`TracksPage.partial`).
        var partial = false
    }

    /// Every page of one read; `partial` when any fresh page was, so the read is not saved.
    struct FetchedPages<Item: Codable & Sendable>: Sendable {
        var pages: [PageRecord<Item>]
        var partial = false
    }

    /// Where a read came from and, when from the cache, why.
    struct Served {
        var origin: HistoryOrigin
        var cause: HistoryCacheCause?
        /// The newest tombstone sequence the value was scrubbed with.
        var deletionSequence: Int64 = 0
        /// The hub's reply was partial: served, not saved.
        var incomplete = false
        var managed = false
    }

    typealias PageFetch<Item: Sendable> = @Sendable (_ cursor: String?, _ ifNoneMatch: String?) async throws
        -> HubResult<Fetched<Item>>

    private func read<Item>(
        _ key: CacheKey, scrub: @escaping (TombstoneScrub, PageRecord<Item>) -> PageRecord<Item>,
        fetch: @escaping PageFetch<Item>
    ) async throws -> (CacheEntry<Item>, Served) {
        try await read(key, scrubAll: { scrubber, pages in pages.map { scrub(scrubber, $0) } }, fetch: fetch)
    }
    private func readLegacy<Item>(
        _ key: CacheKey, undoneOn day: LocalDay?, scrubAll: (TombstoneScrub, [PageRecord<Item>]) -> [PageRecord<Item>],
        fetch: @escaping PageFetch<Item>
    ) async throws -> (CacheEntry<Item>, Served) {
        let readSequence = readOrder.begin(key)
        defer { readOrder.finish(key) }
        let cached: CacheEntry<Item>? = await hub.managedHistoryKnown() ? nil : cache.load(key)
        var entry: CacheEntry<Item>
        let origin: HistoryOrigin
        var cause: HistoryCacheCause?
        var incomplete = false
        do {
            if let cached {
                // Task-local, so it follows this read's requests only: an upload's connection never marks it.
                let reach = HubReach()
                let fetched = try await HubReach.$current.withValue(reach) {
                    try await fetchAllRacing(cached: cached.pages, fetch: fetch, within: cacheDeadline)
                }
                if let fetched {
                    entry = CacheEntry(key: key, fetchedAt: clock(), pages: fetched.pages)
                    origin = .hub
                    incomplete = fetched.partial
                } else {
                    entry = cached
                    origin = .cache
                    // Slow only when this read's own connection was verified; a silent network failure
                    // that outlasts the deadline stays "offline".
                    cause = reach.hasReached ? .slow : .unreachable
                }
            } else {
                let fetched = try await fetchAll(cached: [], fetch: fetch)
                entry = CacheEntry(key: key, fetchedAt: clock(), pages: fetched.pages)
                origin = .hub
                incomplete = fetched.partial
            }
        } catch let error as HubError where Self.isServedFromCache(error) {
            if await hub.managedHistoryKnown() { throw HubError.server(status: 503, code: "history_unavailable") }
            guard let cached else { throw error }
            entry = cached
            origin = .cache
            cause = Self.cacheCause(error)
        }
        lastCacheCause = cause
        // Read after the reply arrived, so a deletion made while the request was out still applies.
        let tombstones = try await store.historyTombstones()
        guard !stopped else { throw CancellationError() }
        // A partial reply is never saved: the saved complete reply stays the offline copy.
        entry = readOrder.save(entry, origin: origin, sequence: readSequence, cache: cache, keep: !incomplete) {
            scrubAll(TombstoneScrub(tombstones: tombstones), $0)
        }
        // Undone import keys (DEC-060) are applied to what is served, not to the cache: once the hub has
        // confirmed the undo, a point it kept for another import must show again, also after a 304.
        if let day {
            let undone = try await store.historyUndoneKeys(on: day)
            if !undone.isEmpty { entry.pages = scrubAll(TombstoneScrub(tombstones: tombstones, undone: undone), entry.pages) }
        }
        // A request begun in legacy mode might finish as the same pairing enrols in recovery.
        if await hub.managedHistoryKnown() { throw HubError.server(status: 503, code: "history_unavailable") }
        let deletionSequence = tombstones.map(\.sequence).max() ?? 0
        return (entry, Served(origin: origin, cause: cause, deletionSequence: deletionSequence, incomplete: incomplete))
    }

    /// `fetchAll` with `deadline` bounding only the wait for the first reply: nil when it passes with
    /// nothing received, after cancelling the request, so no fetch outlives the call. Once a page has
    /// arrived the deadline no longer applies and the rest is awaited. Cancelling the caller cancels both.
    private func fetchAllRacing<Item>(
        cached: [PageRecord<Item>], fetch: @escaping PageFetch<Item>, within deadline: Duration
    ) async throws -> FetchedPages<Item>? {
        let reply = FirstReply()
        return try await withThrowingTaskGroup(of: FetchedPages<Item>?.self) { group in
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
    /// data changed between pages) restarts once from the first page without cached tags. A managed read also
    /// restarts, up to `continuationRestarts` times, when the hub refuses a cursor because its revision moved on.
    private func fetchAll<Item>(
        cached: [PageRecord<Item>], fetch: PageFetch<Item>, mayRestart: Bool = true, reply: FirstReply? = nil,
        continuationRestarts: Int = 0
    ) async throws -> FetchedPages<Item> {
        var pages: [PageRecord<Item>] = []
        var partial = false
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
                return try await fetchAll(
                    cached: [], fetch: fetch, mayRestart: false, reply: reply, continuationRestarts: continuationRestarts)
            } catch HubError.rejected(status: 409, code: "history_recovery_changed", message: _)
                where cursor != nil && continuationRestarts > 0 {
                // The cursor was issued at a revision an upload has moved on since. The fresh first page checks the
                // identity and generation again, so a real recovery still fails there.
                return try await fetchAll(
                    cached: [], fetch: fetch, mayRestart: mayRestart, reply: reply,
                    continuationRestarts: continuationRestarts - 1)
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
                partial = partial || fetched.partial
            }
            if index == 0 { await reply?.mark() }
            cursor = pages[index].next
        } while cursor != nil
        return FetchedPages(pages: pages, partial: partial)
    }

}

extension HistoryStore {
    private func read<Item>(
        _ key: CacheKey, undoneOn day: LocalDay? = nil, scrubAll: (TombstoneScrub, [PageRecord<Item>]) -> [PageRecord<Item>],
        fetch: @escaping PageFetch<Item>
    ) async throws -> (CacheEntry<Item>, Served) {
        if !(await hub.managedHistoryKnown()) {
            do {
                return try await readLegacy(key, undoneOn: day, scrubAll: scrubAll, fetch: fetch)
            } catch let error as HubError where error.holdsRecoveredHistory {
                // First contact with a recovery-aware hub rejects the unbound read.
            }
        }
        return try await readManaged(key, undoneOn: day, scrubAll: scrubAll, fetch: fetch)
    }

    private func readManaged<Item>(
        _ key: CacheKey, undoneOn day: LocalDay?, scrubAll: (TombstoneScrub, [PageRecord<Item>]) -> [PageRecord<Item>],
        fetch: @escaping PageFetch<Item>, mayRetry: Bool = true
    ) async throws -> (CacheEntry<Item>, Served) {
        let held = HubError.server(status: 503, code: "history_unavailable")
        var started: HubRecoveryPosition?
        do {
            guard case let .managed(position) = try await hub.historyStatus() else { throw held }
            started = position
            let head = HubRecoveryServed()
            // A fresh first page is served at the hub's head, at or after `position`; each cursor is bound to the
            // revision the page that issued it was served at.
            let bound: PageFetch<Item> = { cursor, tag in
                let page = cursor == nil ? position : head.position ?? position
                return try await HubRecoveryRead.$served.withValue(head) {
                    try await HubRecoveryRead.$position.withValue(page) { try await fetch(cursor, tag) }
                }
            }
            let fetched = try await fetchAll(cached: [], fetch: bound, continuationRestarts: Self.maxContinuationRestarts)
            let tombstones = try await store.historyTombstones()
            let undone = if let day { try await store.historyUndoneKeys(on: day) } else { [HistoryUndoneKey]() }
            // Every page was served at one head (a cursor is valid only there). A revision landing after it may be
            // another phone's deletion, which this reply would still draw as fresh: only an unmoved head publishes,
            // anything else re-reads (and, still moving after the retry, is busy rather than held).
            guard case let .managed(after) = try await hub.historyStatus(), after == head.position ?? position else {
                throw HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
            }
            let pages = scrubAll(TombstoneScrub(tombstones: tombstones, undone: undone), fetched.pages)
            let served = Served(origin: .hub, deletionSequence: tombstones.map(\.sequence).max() ?? 0,
                                incomplete: fetched.partial, managed: true)
            lastCacheCause = nil
            return (CacheEntry(key: key, fetchedAt: clock(), pages: pages), served)
        } catch HubError.rejected(status: 409, code: "history_recovery_changed", message: _) where mayRetry {
            return try await readManaged(key, undoneOn: day, scrubAll: scrubAll, fetch: fetch, mayRetry: false)
        } catch HubError.rejected(status: 409, code: "history_recovery_changed", message: _) {
            // Still the same recovery: uploads or deletions kept moving the revision on during the read. Busy, not held.
            if let started, case let .managed(now)? = try? await hub.historyStatus(), now.isSameRecovery(as: started) {
                throw HubError.server(status: 503, code: "history_busy")
            }
            throw held
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw held
        }
    }
}
