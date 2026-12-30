import Foundation
import TrackexCore
@testable import TrackexUI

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
    private var sets: [Int: [DayTrack]]
    private var circles: [ZoneCircle]
    private var origin: HistoryOrigin = .hub
    private var cacheCause: HistoryCacheCause?
    private var failing = false
    private var incomplete = false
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
    /// Replies mix saved days with the hub's, or leave days out (`HistoryValue.incomplete`).
    func setIncomplete(_ incomplete: Bool) { self.incomplete = incomplete }
    /// The held tracks read throws `error` once released, instead of answering.
    func failHeldTracks(_ error: any Error) { heldError = error }
    private var heldError: (any Error)?
    /// A day deleted on the phone, next in store order. Reads already returned keep it; later reads drop it.
    func deleteDay(_ day: LocalDay) {
        deletionSequence += 1
        deletions[day] = deletionSequence
    }
    /// The next tracks read answers with what is stored now, but only after `release()`.
    func holdNextTracks() { holdNext = true }
    var isHolding: Bool { held != nil }
    /// Waits, for at most five seconds, until a read is held; false when none arrived (a skipped fetch), so a test
    /// fails on its own expectation instead of hanging the suite.
    func waitUntilHolding() async -> Bool {
        for _ in 0..<1000 {
            if held != nil { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return held != nil
    }
    /// Answers the held read, or takes back a hold no read has reached yet: a read that comes after the test stopped
    /// waiting must not park with nobody left to release it.
    func release() {
        holdNext = false
        held?.resume()
        held = nil
    }

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        dayCalls.append((start, end))
        if failing { throw MapStubError() }
        return HistoryValue(value: [], origin: origin, fetchedAt: Date())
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
            origin: origin, fetchedAt: Date(), cacheCause: cacheCause, deletionSequence: deletionSequence,
            incomplete: incomplete)
        if holdNext {
            holdNext = false
            await withCheckedContinuation { held = $0 }
            if let error = heldError {
                heldError = nil
                throw error
            }
        }
        return value
    }

    func clipCircles() async throws -> [ZoneCircle] {
        clipCalls += 1
        if rulesFailing { throw MapStubError() }
        return circles
    }

    private var rulesFailing = false
    private var rulesRevision: Int64?
    /// Reads of the zones and deleted areas fail while set (an unreadable rule store).
    func setRulesFailing(_ failing: Bool) { rulesFailing = failing }
    func setCircles(_ circles: [ZoneCircle]) { self.circles = circles }
    /// The rules revision the reads carry and `rulesRevisionNow` answers; nil (the default) is a reader without a store.
    func setRulesRevision(_ revision: Int64?) { rulesRevision = revision; revisionBox.set(revision) }
    /// What `rulesRevisionNow` answers, readable without awaiting (the protocol asks synchronously).
    nonisolated let revisionBox = RevisionBox()

    func clipRules() async throws -> ClipRules {
        ClipRules(circles: try await clipCircles(), purgedAreas: try await purgedAreas(), revision: rulesRevision)
    }

    nonisolated func rulesRevisionNow() -> Int64? { revisionBox.value }

    private var areas: [PurgedArea] = []
    func setPurgedAreas(_ areas: [PurgedArea]) { self.areas = areas }
    func purgedAreas() async throws -> [PurgedArea] { areas }

    func invalidate(after target: DeletionTarget) async {}

    /// The next day-deletions read answers with what is stored now, but only after `releaseDeletions()`.
    func holdDeletionsRead() { holdNextDeletions = true }
    var isHoldingDeletions: Bool { heldDeletions != nil }
    /// As `release()`, for the day-deletions read only.
    func releaseDeletions() {
        holdNextDeletions = false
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

final class RevisionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int64?
    var value: Int64? { lock.withLock { stored } }
    func set(_ value: Int64?) { lock.withLock { stored = value } }
}

/// `ZoneStoring` whose updates stream emits the given zone lists. Each subscription takes the next plan; the last
/// plan repeats. A plan that `finishes` ends its stream after the emissions (the store's observation failing);
/// the others stay open until cancelled.
final class MapStubZones: ZoneStoring, @unchecked Sendable {
    struct Plan { var emissions: [[Zone]]; var finishes: Bool }
    private let plans: [Plan]
    private let lock = NSLock()
    private var taken = 0
    var subscriptions: Int { lock.withLock { taken } }

    init(emissions: [[Zone]], finishes: Bool = false) { plans = [Plan(emissions: emissions, finishes: finishes)] }
    init(plans: [Plan]) { self.plans = plans }

    func zones() async throws -> [Zone] { plans.last?.emissions.last ?? [] }
    func save(_ zone: Zone) async throws {}
    func remove(id: UUID) async throws {}

    func updates() -> AsyncStream<[Zone]> {
        let plan = lock.withLock { () -> Plan in
            defer { taken += 1 }
            return plans[min(taken, plans.count - 1)]
        }
        return AsyncStream { continuation in
            for zones in plan.emissions { continuation.yield(zones) }
            if plan.finishes { continuation.finish() }
        }
    }
}

extension MapModel {
    /// Follows the zones until every emission of the first subscription has been applied, then stops.
    func followZones(untilApplied count: Int) async {
        let task = Task { await followZones() }
        for _ in 0..<2_000 where zoneUpdatesApplied < count { await Task.yield(); try? await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        await task.value
    }
}
