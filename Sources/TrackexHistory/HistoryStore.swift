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
/// every cached view at once. The files of queries that are not read again are scrubbed as soon as the
/// deletion is stored (`scrubSavedReplies`).
public actor HistoryStore: HistoryReading {
    let hub: any HubAPI
    let store: PhoneStore
    let cache: HistoryDiskCache
    let clock: @Sendable () -> Date
    private let cacheDeadline: Duration
    /// Asked to flush once when a read found a restored hub and queued the deletions again (issue #216).
    private let outbox: (any Outbox)?
    private var readOrder = HistoryCacheReadOrder()
    private(set) var stopped = false
    /// Follows the phone's deletions for as long as this store lives (`scrubSavedReplies`).
    private let follower: DeletionFollower
    /// Bumped when `scrubSavedReplies` starts on the files, so a read that took its tombstones before reads them again.
    var savedScrubs = 0
    /// The last scrub could not finish (the phone was locked); the next read asks for it again.
    var savedScrubDue = false
    let diagnostics: (any DiagnosticsLog)?
    /// The kind of error that last withheld managed history, already logged.
    var lastHeldKind: String?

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
        cacheDeadline: Duration = .seconds(8), outbox: (any Outbox)? = nil, diagnostics: (any DiagnosticsLog)? = nil
    ) {
        self.init(
            hub: hub, store: store, cacheDirectory: cacheDirectory, disk: CacheDisk(), clock: clock,
            cacheDeadline: cacheDeadline, outbox: outbox, diagnostics: diagnostics)
    }

    init(
        hub: any HubAPI, store: PhoneStore, cacheDirectory: URL, disk: CacheDisk,
        clock: @escaping @Sendable () -> Date = { Date() }, cacheDeadline: Duration = .seconds(8),
        outbox: (any Outbox)? = nil, diagnostics: (any DiagnosticsLog)? = nil
    ) {
        self.diagnostics = diagnostics
        self.outbox = outbox
        self.cacheDeadline = cacheDeadline
        self.hub = hub
        self.store = store
        cache = HistoryDiskCache(directory: cacheDirectory, disk: disk)
        self.clock = clock
        let follower = DeletionFollower()
        self.follower = follower
        let revisions = store.rulesRevisionUpdates()
        follower.follow(Task { [weak self] in
            for await _ in revisions { await self?.scrubSavedReplies() }
        })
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
        var offline: (any Error)?
        do {
            let (entry, hubServed) = try await read(.day(date), scrubAll: { $0.detail($1) }, fetch: fetch)
            (items, served, fetchedAt) = (entry.items, hubServed, entry.fetchedAt)
        } catch where Self.phoneOnlyCause(error) != nil {
            // No cached reply and no hub: the phone's own points still show, marked partial.
            (items, served, fetchedAt, offline) = ([], Served(origin: .cache, cause: Self.phoneOnlyCause(error)), clock(), error)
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

    public func stop() {
        stopped = true
        follower.stop()
    }

    /// Clears the `ETag` of every cached query the deletion can have changed, so the next read
    /// refetches each of its pages; until then the cached items remain the offline fallback, scrubbed when
    /// the deletion was stored.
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

    private func read<Item: Equatable>(
        _ key: CacheKey, scrub: @escaping (TombstoneScrub, PageRecord<Item>) -> PageRecord<Item>,
        fetch: @escaping PageFetch<Item>
    ) async throws -> (CacheEntry<Item>, Served) {
        try await read(key, scrubAll: { scrubber, pages in pages.map { scrub(scrubber, $0) } }, fetch: fetch)
    }
    private struct LegacyFetch<Item: Codable & Sendable> {
        let entry: CacheEntry<Item>
        let origin: HistoryOrigin
        let cause: HistoryCacheCause?
        let incomplete: Bool
    }

    /// The fetch of a legacy read: the hub's pages, or the cached ones when the hub cannot be reached in time.
    private func fetchLegacy<Item>(
        _ key: CacheKey, cached: CacheEntry<Item>?, storeMarks: HubStoreMarks, fetch: @escaping PageFetch<Item>
    ) async throws -> LegacyFetch<Item> {
        let entry: CacheEntry<Item>
        let origin: HistoryOrigin
        var cause: HistoryCacheCause?
        var incomplete = false
        do {
            if let cached {
                // Task-local, so it follows this read's requests only: an upload's connection never marks it.
                let reach = HubReach()
                let fetched = try await HubStoreMarks.$current.withValue(storeMarks) {
                    try await HubReach.$current.withValue(reach) {
                        try await fetchAllRacing(cached: cached.pages, fetch: fetch, within: cacheDeadline)
                    }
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
                let fetched = try await HubStoreMarks.$current.withValue(storeMarks) {
                    try await fetchAll(cached: [], fetch: fetch)
                }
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
        return LegacyFetch(entry: entry, origin: origin, cause: cause, incomplete: incomplete)
    }

    private func readLegacy<Item: Equatable>(
        _ key: CacheKey, scrubAll: (TombstoneScrub, [PageRecord<Item>]) -> [PageRecord<Item>], fetch: @escaping PageFetch<Item>
    ) async throws -> (CacheEntry<Item>, Served) {
        let readSequence = readOrder.begin(key)
        defer { readOrder.finish(key) }
        let cached: CacheEntry<Item>? = await hub.managedHistoryKnown() ? nil : cache.load(key)
        // DEC-064: the hub's database mark, from this read's own replies, checked before tombstones are applied.
        let storeMarks = HubStoreMarks()
        let startedAt = clock()
        let fetched = try await fetchLegacy(key, cached: cached, storeMarks: storeMarks, fetch: fetch)
        var entry = fetched.entry
        let (origin, cause, incomplete) = (fetched.origin, fetched.cause, fetched.incomplete)
        lastCacheCause = cause
        // A hub restored from an older copy no longer vouches for the deletions it confirmed: they apply again
        // (and go to the hub again, with the points this phone stores) before this read is scrubbed. Older hubs send
        // no mark.
        if let mark = storeMarks.latest, try await store.repairAfterRestore(mark, requestedAt: startedAt), let outbox {
            // The restored hub is repaired now, not at the next unrelated upload. Not awaited: a flush can wait on
            // the network and this read must not.
            Task { await outbox.flush() }
        }
        // Read after the reply arrived, so a deletion made while the request was out still applies; read again when
        // the saved files were scrubbed meanwhile, or this save would bring back what that took out.
        var scrub: TombstoneScrub
        var scrubsBefore: Int
        repeat {
            scrubsBefore = savedScrubs
            scrub = try await self.scrub(for: key, readSince: entry.readSince)
        } while scrubsBefore != savedScrubs
        guard !stopped else { throw CancellationError() }
        // A partial reply is never saved: the saved complete reply stays the offline copy.
        entry = readOrder.save(entry, origin: origin, sequence: readSequence, cache: cache, keep: !incomplete) {
            scrubAll(scrub, $0)
        }
        if savedScrubDue { Task { await scrubSavedReplies() } }
        // A request begun in legacy mode might finish as the same pairing enrols in recovery.
        if await hub.managedHistoryKnown() { throw HubError.server(status: 503, code: "history_unavailable") }
        return (entry, Served(origin: origin, cause: cause, deletionSequence: scrub.sequence, incomplete: incomplete))
    }
}

extension HistoryStore {
    private func read<Item: Equatable>(
        _ key: CacheKey, scrubAll: (TombstoneScrub, [PageRecord<Item>]) -> [PageRecord<Item>], fetch: @escaping PageFetch<Item>
    ) async throws -> (CacheEntry<Item>, Served) {
        if !(await hub.managedHistoryKnown()) {
            do {
                return try await readLegacy(key, scrubAll: scrubAll, fetch: fetch)
            } catch let error as HubError where error.holdsRecoveredHistory {
                // First contact with a recovery-aware hub rejects the unbound read.
            }
        }
        return try await readManaged(key, scrubAll: scrubAll, fetch: fetch)
    }

    private func readManaged<Item: Equatable>(
        _ key: CacheKey, scrubAll: (TombstoneScrub, [PageRecord<Item>]) -> [PageRecord<Item>],
        fetch: @escaping PageFetch<Item>, mayRetry: Bool = true
    ) async throws -> (CacheEntry<Item>, Served) {
        let held = HubError.server(status: 503, code: "history_unavailable")
        var started: HubRecoveryPosition?
        do {
            guard case let .managed(position) = try await hub.historyStatus() else { throw held }
            started = position
            // Managed history is never read from the cache again, so what was saved before it goes.
            cache.removeAll()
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
            var entry = CacheEntry(key: key, fetchedAt: clock(), pages: fetched.pages)
            // Every page was served at one head (a cursor is valid only there). A revision landing after it may be
            // another phone's deletion, which this reply would still draw as fresh: only an unmoved head publishes,
            // anything else re-reads (and, still moving after the retry, is busy rather than held).
            guard case let .managed(after) = try await hub.historyStatus(), after == head.position ?? position else {
                throw HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
            }
            // Read after the last wait on the hub: an undo or a deletion made during it leaves the hub's revision
            // unchanged until it is uploaded.
            let scrub = try await self.scrub(for: key, readSince: entry.readSince)
            entry.pages = scrubAll(scrub, entry.pages)
            let served = Served(origin: .hub, deletionSequence: scrub.sequence, incomplete: fetched.partial, managed: true)
            (lastCacheCause, lastHeldKind) = (nil, nil)
            return (entry, served)
        } catch HubError.rejected(status: 409, code: "history_recovery_changed", message: _) where mayRetry {
            return try await readManaged(key, scrubAll: scrubAll, fetch: fetch, mayRetry: false)
        } catch HubError.rejected(status: 409, code: "history_recovery_changed", message: _) {
            // Still the same recovery: uploads or deletions kept moving the revision on during the read. Busy, not held.
            if let started, case let .managed(now)? = try? await hub.historyStatus(), now.isSameRecovery(as: started) {
                throw HubError.server(status: 503, code: "history_busy")
            }
            throw held
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as HubError where error.holdsRecoveredHistory {
            throw held
        } catch {
            // Withheld all the same, but the owner is told what failed: the network or the pairing, not a recovery.
            throw heldHistory(after: error)
        }
    }
}
