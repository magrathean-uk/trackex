import Foundation

public enum HistoryOrigin: Sendable, Hashable {
    case hub
    /// Served from the disk cache because the hub was unreachable.
    case cache
}

public struct HistoryValue<Value: Sendable>: Sendable {
    public var value: Value
    public var origin: HistoryOrigin
    public var fetchedAt: Date
    /// Why the value came from the cache; nil when it came from the hub.
    public var cacheCause: HistoryCacheCause?
    /// True when the hub could not be asked and nothing was cached, so only the phone's own points are shown.
    public var partial: Bool
    /// True when the hub answered without days it has not built yet (a partial tracks reply). The value is
    /// shown but not saved, so the saved complete reply stays the offline copy and the next read asks again.
    public var incomplete: Bool
    /// Days read earlier than `fetchedAt` (left out of a partial reply and filled in from the saved one), each with
    /// its own read time, so clipping cuts a deleted area from each day by when that day was read.
    public var dayFetchedAt: [LocalDay: Date]
    /// The newest local deletion (tombstone row id, store order) applied to the value; 0 when none was.
    /// A deletion with a higher sequence was made after the value was scrubbed, whatever the clock says.
    public var deletionSequence: Int64

    public init(
        value: Value, origin: HistoryOrigin, fetchedAt: Date, cacheCause: HistoryCacheCause? = nil, partial: Bool = false,
        deletionSequence: Int64 = 0, incomplete: Bool = false, dayFetchedAt: [LocalDay: Date] = [:]
    ) {
        self.dayFetchedAt = dayFetchedAt
        self.cacheCause = cacheCause
        self.partial = partial
        self.incomplete = incomplete
        self.deletionSequence = deletionSequence
        self.value = value
        self.origin = origin
        self.fetchedAt = fetchedAt
    }
}

/// A day's full-resolution points, every cursor page merged, plus the phone's points not yet uploaded.
public struct DayDetail: Sendable, Hashable {
    public var date: LocalDay
    public var points: [Point]

    public init(date: LocalDay, points: [Point]) {
        self.date = date
        self.points = points
    }
}

public struct TrackSet: Sendable, Hashable {
    public var period: TrackPeriod
    public var level: Int
    public var days: [DayTrack]

    public init(period: TrackPeriod, level: Int, days: [DayTrack]) {
        self.period = period
        self.level = level
        self.days = days
    }
}

/// History for the map and day views (interfaces 4 and 8).
///
/// Every value has the phone's tombstones applied, whether fetched or cached: a tombstoned day is
/// removed, and an area tombstone clips the days up to its `deleted_at` like a zone. Requests use
/// `If-None-Match` and follow every cursor page; an unreachable hub yields the cached value.
public protocol HistoryReading: Sendable {
    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]>
    /// The saved copy of the same day-index read, scrubbed as a served one, without asking the hub; nil when
    /// nothing is saved. Lets a list show at once while the hub is asked.
    func savedDays(from start: LocalDay, to end: LocalDay) async -> HistoryValue<[DaySummary]>?
    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail>
    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet>
    /// The zones the renderer, hit-testing and export must clip out. Area tombstones are applied to the values
    /// themselves, only to what was recorded before their deletion.
    func clipCircles() async throws -> [ZoneCircle]
    /// Every area tombstone, oldest first. A value read earlier carries none made since, so a view that keeps
    /// one (the map's loaded levels, a day's points, an export) applies these to it as well, only to what was
    /// recorded before each deletion (`PurgedArea`), and never clips a later route through a removed zone (#75).
    func purgedAreas() async throws -> [PurgedArea]
    /// Drops cache entries a confirmed deletion affected, so the next read refetches them.
    func invalidate(after target: DeletionTarget) async
    /// Each locally deleted day with the sequence (store order) of its latest deletion. A value whose
    /// `deletionSequence` is lower was scrubbed before that deletion and may still hold the day, so the
    /// map leaves it out of every drawing made from such a value.
    func dayDeletions() async throws -> [LocalDay: Int64]
    /// Zones, deleted areas and the rules revision, read together (`ClipRules`).
    func clipRules() async throws -> ClipRules
    /// The rules revision now and after each change; finishes at once for a reader whose rules cannot change.
    func clipRuleChanges() -> AsyncStream<Int64>
    /// The store's rules revision read right now, synchronously, for a check that must not await before it acts
    /// (publishing a GPX file, round 3 blocker 5); nil for a reader without a store or when it cannot be read.
    func rulesRevisionNow() -> Int64?
}

extension HistoryReading {
    public func dayDeletions() async throws -> [LocalDay: Int64] { [:] }

    /// The zones and deleted areas in force with the store's rules revision, read together. Readers without a
    /// phone store read the two lists one after the other and have no revision.
    public func clipRules() async throws -> ClipRules {
        ClipRules(circles: try await clipCircles(), purgedAreas: try await purgedAreas(), revision: nil)
    }

    /// One element now and after every zone, deletion or import undo written; finishes at once for readers
    /// without a phone store, whose rules do not change.
    public func clipRuleChanges() -> AsyncStream<Int64> { AsyncStream { $0.finish() } }

    public func rulesRevisionNow() -> Int64? { nil }
}

/// The rules a view or export clips by, read in one go (round 2 review): zones, deleted areas, and the store's
/// rules revision (nil without a store). Equal revisions mean no zone or deletion was written in between.
public struct ClipRules: Sendable, Hashable {
    public var circles: [ZoneCircle]
    public var purgedAreas: [PurgedArea]
    public var revision: Int64?

    public init(circles: [ZoneCircle], purgedAreas: [PurgedArea], revision: Int64?) {
        self.circles = circles
        self.purgedAreas = purgedAreas
        self.revision = revision
    }
}

extension HistoryReading {
    /// No deleted areas, for readers without a phone store.
    public func purgedAreas() async throws -> [PurgedArea] { [] }

    /// No saved copy, for readers without a cache.
    public func savedDays(from start: LocalDay, to end: LocalDay) async -> HistoryValue<[DaySummary]>? { nil }
}
