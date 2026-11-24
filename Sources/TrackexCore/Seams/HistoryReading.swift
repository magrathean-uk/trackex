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
    /// The newest local deletion (tombstone row id, store order) applied to the value; 0 when none was.
    /// A deletion with a higher sequence was made after the value was scrubbed, whatever the clock says.
    public var deletionSequence: Int64

    public init(
        value: Value, origin: HistoryOrigin, fetchedAt: Date, cacheCause: HistoryCacheCause? = nil,
        deletionSequence: Int64 = 0
    ) {
        self.cacheCause = cacheCause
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
    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail>
    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet>
    /// Zones and area tombstones the renderer must clip out.
    func clipCircles() async throws -> [ZoneCircle]
    /// Drops cache entries a confirmed deletion affected, so the next read refetches them.
    func invalidate(after target: DeletionTarget) async
    /// Each locally deleted day with the sequence (store order) of its latest deletion. A value whose
    /// `deletionSequence` is lower was scrubbed before that deletion and may still hold the day, so the
    /// map leaves it out of every drawing made from such a value.
    func dayDeletions() async throws -> [LocalDay: Int64]
}

extension HistoryReading {
    public func dayDeletions() async throws -> [LocalDay: Int64] { [:] }
}
