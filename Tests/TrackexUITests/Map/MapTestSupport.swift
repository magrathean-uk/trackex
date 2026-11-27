import Foundation
import TrackexCore

/// Local metres around (51, 0) to coordinates and back, for fixtures.
enum MapFixture {
    static let origin = Coordinate(latitude: 51, longitude: 0)
    static let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

    static func coordinate(_ east: Double, _ north: Double) -> Coordinate {
        Coordinate(
            latitude: origin.latitude + north / metresPerDegree,
            longitude: origin.longitude + east / (metresPerDegree * cos(origin.latitude * .pi / 180)))
    }

    static func line(_ metres: [(Double, Double)], speed: Double? = nil) -> TrackLine {
        TrackLine(coordinates: metres.map { coordinate($0.0, $0.1) }, source: .phone, meanSpeed: speed, visits: 1)
    }

    static func day(_ text: String) -> LocalDay { LocalDay(text)! }

    /// One east-west line per day, `north` metres apart, so each day is tappable on its own.
    static func days(_ dates: [String], spacing: Double = 500) -> [DayTrack] {
        dates.enumerated().map { index, date in
            let north = Double(index) * spacing
            return DayTrack(date: day(date), lines: [line([(-1000, north), (1000, north)])])
        }
    }
}

struct MapStubError: Error {}

/// `HistoryReading` over fixed track sets, counting every call.
actor MapStubHistory: HistoryReading {
    private(set) var trackCalls: [(period: TrackPeriod, level: Int)] = []
    private(set) var clipCalls = 0
    private(set) var dayCalls: [(from: LocalDay, to: LocalDay)] = []
    private var summaries: [DaySummary] = []
    private var daysFailing = false
    private var sets: [Int: [DayTrack]]
    private var circles: [ZoneCircle]
    private var origin: HistoryOrigin = .hub
    private var cacheCause: HistoryCacheCause?
    private var failing = false
    private var holdNext = false
    private var held: CheckedContinuation<Void, Never>?
    private var deletions: [LocalDay: Int64] = [:]
    private var holdNextDeletions = false
    private var heldDeletions: CheckedContinuation<Void, Never>?
    /// The newest local deletion, as the tombstone row id; a tracks read is scrubbed up to it.
    private var deletionSequence: Int64 = 0

    init(levels: [Int: [DayTrack]], circles: [ZoneCircle] = []) {
        sets = levels
        self.circles = circles
    }

    func setDays(_ days: [DayTrack], level: Int) { sets[level] = days }
    func setOrigin(_ origin: HistoryOrigin) { self.origin = origin }
    func setCacheCause(_ cause: HistoryCacheCause?) { cacheCause = cause }
    func setFailing(_ failing: Bool) { self.failing = failing }
    func setSummaries(_ summaries: [DaySummary]) { self.summaries = summaries }
    func setDaysFailing(_ failing: Bool) { daysFailing = failing }
    /// A day deleted on the phone, next in store order. Reads already returned keep it; later reads drop it.
    func deleteDay(_ day: LocalDay) {
        deletionSequence += 1
        deletions[day] = deletionSequence
    }
    /// The next tracks read answers with what is stored now, but only after `release()`.
    func holdNextTracks() { holdNext = true }
    var isHolding: Bool { held != nil }
    func release() {
        held?.resume()
        held = nil
    }
    var callCount: Int { trackCalls.count + clipCalls + dayCalls.count }

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        dayCalls.append((start, end))
        if failing || daysFailing { throw MapStubError() }
        let value = summaries.filter { $0.date >= start && $0.date <= end }
        return HistoryValue(value: value, origin: origin, fetchedAt: Date())
    }

    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> {
        throw MapStubError()
    }

    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        trackCalls.append((period, level))
        if failing { throw MapStubError() }
        let deleted = deletions
        var days = sets[level] ?? []
        if case let .day(day) = period { days = days.filter { $0.date == day } }
        let value = HistoryValue(
            value: TrackSet(period: period, level: level, days: days.filter { deleted[$0.date] == nil }),
            origin: origin, fetchedAt: Date(), cacheCause: cacheCause, deletionSequence: deletionSequence)
        if holdNext {
            holdNext = false
            await withCheckedContinuation { held = $0 }
        }
        return value
    }

    func clipCircles() async throws -> [ZoneCircle] {
        clipCalls += 1
        return circles
    }

    private var areas: [PurgedArea] = []
    func setPurgedAreas(_ areas: [PurgedArea]) { self.areas = areas }
    func purgedAreas() async throws -> [PurgedArea] { areas }

    func invalidate(after target: DeletionTarget) async {}

    /// The next day-deletions read answers with what is stored now, but only after `releaseDeletions()`.
    func holdDeletionsRead() { holdNextDeletions = true }
    var isHoldingDeletions: Bool { heldDeletions != nil }
    func releaseDeletions() {
        heldDeletions?.resume()
        heldDeletions = nil
    }

    func dayDeletions() async throws -> [LocalDay: Int64] {
        let snapshot = deletions
        if holdNextDeletions {
            holdNextDeletions = false
            await withCheckedContinuation { heldDeletions = $0 }
        }
        return snapshot
    }
}

/// `ZoneStoring` whose updates stream emits the given zone lists, then finishes.
struct MapStubZones: ZoneStoring {
    let emissions: [[Zone]]

    func zones() async throws -> [Zone] { emissions.last ?? [] }
    func save(_ zone: Zone) async throws {}
    func remove(id: UUID) async throws {}

    func updates() -> AsyncStream<[Zone]> {
        AsyncStream { continuation in
            for zones in emissions { continuation.yield(zones) }
            continuation.finish()
        }
    }
}
