import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHistory

/// Sample data (item 12G): a fictional history along real roads across all five speed bands, swapped in per call, and no write
/// reaching the store, the outbox or the zones while it is on.
@Suite struct DemoHistoryTests {
    private let today = LocalDay("2026-11-25")!

    private var sample: DemoHistory { DemoHistory(today: today, clock: { Date(timeIntervalSince1970: 0) }) }

    @Test func theSampleEndsYesterdayAndListsEachDayOnce() async throws {
        let days = try await sample.days(from: LocalDay("0001-01-01")!, to: LocalDay("9999-12-31")!).value
        #expect(days.count == DemoHistory.dayCount)
        #expect(days.map(\.date) == days.map(\.date).sorted())
        #expect(days.last?.date == LocalDay("2026-11-24"))
        #expect(!days.contains { $0.date == today })
        for summary in days {
            let detail = try await sample.day(summary.date).value
            #expect(summary.pointCount == detail.points.count)
            #expect(summary.distanceMetres > 0)
            #expect(detail.points.first?.breakBefore == true)
            #expect(detail.points.allSatisfy { LocalDay(utcInstant: $0.timestamp) == summary.date })
        }
    }

    /// Boundaries 7, 15, 35 and 90 km/h; a boundary belongs to the faster band (docs/design/DESIGN.md).
    private static func band(_ metresPerSecond: Double) -> Int {
        [7.0, 15, 35, 90].filter { metresPerSecond * 3.6 >= $0 }.count
    }

    @Test func theTracksShowAllFiveSpeedBands() async throws {
        let tracks = try await sample.tracks(period: .all, level: 0).value
        #expect(tracks.days.count == DemoHistory.dayCount)
        let bands = Set(tracks.days.flatMap(\.lines).compactMap(\.meanSpeed).map(Self.band))
        #expect(bands == [0, 1, 2, 3, 4])
    }

    /// The lines follow roads: no two consecutive points of a leg, and no two vertices of a route it is drawn
    /// along, are more than 400 m apart, so nothing cuts straight across the map.
    @Test func noLegJumpsAcrossTheMap() async throws {
        for date in sample.days {
            let points = try await sample.day(date).value.points
            for (previous, point) in zip(points, points.dropFirst()) where !point.breakBefore {
                #expect(previous.distance(to: point) <= DemoRouteBook.maximumGapMetres, "\(date)")
            }
        }
        for leg in DemoHistory.legs {
            let line = leg.route.bakedLine
            let longest = zip(line, line.dropFirst()).map { ZoneGeometry.distance(from: $0, to: $1) }.max() ?? 0
            #expect(longest <= DemoRouteBook.maximumGapMetres, "\(leg.route.name)")
        }
    }

    /// A routine, not five lines: at least eight trips, most days different, the commute on several days.
    @Test func theDaysLookLikeARoutine() {
        let plans = (0..<DemoHistory.dayCount).map(DemoHistory.legIndices(day:))
        #expect(Set(plans.joined()).count >= 8)
        #expect(Set(plans).count >= DemoHistory.dayCount - 4)
        let commuteIn = DemoHistory.legs.firstIndex { $0.route.name == "commuteIn" }
        #expect(plans.filter { $0.contains(commuteIn ?? -1) }.count >= 5)
        #expect(Set(DemoHistory.legs.map(\.route.travel)) == [.walking, .cycling, .driving])
    }

    @Test func everyPointIsSyntheticAndNearTheTown() async throws {
        let centre = Point(
            timestamp: Date(), utcOffsetMinutes: 0, latitude: DemoHistory.centre.latitude,
            longitude: DemoHistory.centre.longitude, altitude: nil, horizontalAccuracy: 5, speed: -1, course: -1,
            source: .phone)
        for date in sample.days {
            for point in try await sample.day(date).value.points {
                #expect(point.distance(to: centre) <= DemoHistory.maximumReachMetres)
                #expect(point.source == .phone && point.importRun == nil && !point.synthetic)
            }
        }
    }

    @Test func aPeriodReturnsOnlyItsDays() async throws {
        let day = LocalDay("2026-11-20")!
        let one = try await sample.tracks(period: .day(day), level: 3).value
        #expect(one.days.map(\.date) == [day])
        let october = try await sample.tracks(period: .month(year: 2026, month: 10), level: 3).value
        #expect(october.days.isEmpty)
        let range = try await sample.days(from: LocalDay("2026-11-20")!, to: LocalDay("2026-11-21")!).value
        #expect(range.map(\.date) == [LocalDay("2026-11-20")!, LocalDay("2026-11-21")!])
        #expect(try await sample.day(today).value.points.isEmpty)
        #expect(try await sample.clipCircles().isEmpty)
    }

    @Test func theHistorySwitchesPerCallAndLeavesCleanly() async throws {
        let sampleData = SampleDataSwitch()
        let real = StubHistory()
        let history = SampleSwitchedHistory(real: real, sample: sample, sampleData: sampleData)
        let all = (LocalDay("0001-01-01")!, LocalDay("9999-12-31")!)

        #expect(try await history.days(from: all.0, to: all.1).value.isEmpty)
        sampleData.set(true)
        #expect(try await history.days(from: all.0, to: all.1).value.count == DemoHistory.dayCount)
        #expect(try await history.tracks(period: .all, level: 0).value.days.count == DemoHistory.dayCount)
        #expect(real.reads == 1)
        var updates = history.clipRuleChanges().makeAsyncIterator()
        #expect(await updates.next() == nil)
        sampleData.set(false)
        // Back to the owner's history only: no sample day remains.
        #expect(try await history.days(from: all.0, to: all.1).value.isEmpty)
        #expect(try await history.tracks(period: .all, level: 0).value.days.isEmpty)
        #expect(real.reads == 3)
    }

    /// The map hides a locally deleted day only if the switch passes the owner's deletions on (#170).
    @Test func theOwnersDayDeletionsPassThroughAndTheSampleHasNone() async throws {
        let sampleData = SampleDataSwitch()
        let history = SampleSwitchedHistory(real: StubHistory(), sample: sample, sampleData: sampleData)
        #expect(try await history.dayDeletions() == [LocalDay("2026-11-20")!: 4])
        sampleData.set(true)
        #expect(try await history.dayDeletions().isEmpty)
    }

    @Test func aReadBegunBeforeTheSwitchChangedIsReadAgainFromTheNewSource() async throws {
        let sampleData = SampleDataSwitch()
        // The owner's read completes only after sample data was entered, and the sample's after it was left.
        let real = SwitchingHistory(sampleData: sampleData, to: true)
        let history = SampleSwitchedHistory(real: real, sample: sample, sampleData: sampleData)
        #expect(try await history.tracks(period: .all, level: 0).value.days.count == DemoHistory.dayCount)

        let leaving = SampleSwitchedHistory(
            real: StubHistory(), sample: SwitchingHistory(sampleData: sampleData, to: false), sampleData: sampleData)
        #expect(sampleData.isOn)
        #expect(try await leaving.tracks(period: .all, level: 0).value.days.isEmpty)
    }

    @Test func realZonesAndPendingDeletionsNeverReachTheSample() async throws {
        let sampleData = SampleDataSwitch(isOn: true)
        let zone = Zone(
            id: UUID(), name: "Z", circle: ZoneCircle(centre: DemoHistory.centre, radiusMetres: 500))
        let switched = SampleSwitchedZones(real: RecordingZones(list: [zone]), sampleData: sampleData)
        let deletions = SampleSwitchedDeletions(real: RecordingDeletions(pendingDay: LocalDay("2026-11-24")!), sampleData: sampleData)
        #expect(try await switched.forReaders.zones().isEmpty)
        var updates = switched.forReaders.updates().makeAsyncIterator()
        #expect(await updates.next() == [])
        #expect(try await deletions.pending().isEmpty)
        #expect(try await deletions.refusedDays().isEmpty)
        // The watch and the zone gates still read the owner's zones.
        #expect(try await switched.zones() == [zone])

        sampleData.set(false)
        #expect(try await switched.forReaders.zones() == [zone])
        #expect(try await deletions.pending().count == 1)
        #expect(try await deletions.refusedDays().count == 1, "the days the hub refused reach Settings")
    }

    @Test func nothingIsStoredUploadedDeletedOrZonedWhileSampleDataIsOn() async throws {
        let sampleData = SampleDataSwitch(isOn: true)
        let sink = RecordingSink()
        let outbox = RecordingOutbox()
        let zones = RecordingZones()
        let deletions = RecordingDeletions()
        let switchedSink = SampleSwitchedSink(real: sink, sampleData: sampleData)
        let switchedOutbox = SampleSwitchedOutbox(real: outbox, sampleData: sampleData)
        let switchedZones = SampleSwitchedZones(real: zones, sampleData: sampleData)
        let switchedDeletions = SampleSwitchedDeletions(real: deletions, sampleData: sampleData)
        let point = try #require(try await sample.day(LocalDay("2026-11-24")!).value.points.first)
        let zone = Zone(id: UUID(), name: "Home", circle: ZoneCircle(centre: point.coordinate, radiusMetres: 100))

        await #expect(throws: SampleDataError.sampleDataActive) {
            try await switchedSink.commit([point], origin: .phone, endOfStream: false)
        }
        await #expect(throws: SampleDataError.sampleDataActive) {
            try await switchedSink.raiseFloor(installID: UUID(), ackedThrough: 3)
        }
        await switchedOutbox.flush()
        await #expect(throws: SampleDataError.sampleDataActive) { try await switchedZones.save(zone) }
        await #expect(throws: SampleDataError.sampleDataActive) { try await switchedZones.remove(id: zone.id) }
        await #expect(throws: SampleDataError.sampleDataActive) {
            try await switchedDeletions.delete(.day(LocalDay("2026-11-24")!))
        }
        #expect(sink.commits == 0 && outbox.flushes == 0 && zones.writes == 0 && deletions.deletes == 0)
        // The owner's zones still read as they are (the watch and the zone gate use them).
        #expect(try await switchedZones.zones().isEmpty)

        sampleData.set(false)
        _ = try await switchedSink.commit([point], origin: .phone, endOfStream: false)
        await switchedOutbox.flush()
        try await switchedZones.save(zone)
        _ = try await switchedDeletions.delete(.day(LocalDay("2026-11-24")!))
        #expect(sink.commits == 1 && outbox.flushes == 1 && zones.writes == 1 && deletions.deletes == 1)
    }

    @Test func routeTilesAreOffWhileSampleDataIsOn() async throws {
        let sampleData = SampleDataSwitch(isOn: true)
        let real = RecordingTiles()
        let tiles = SampleSwitchedRouteTiles(real: real, sampleData: sampleData)
        let key = try #require(RouteTileKey(z: 2, x: 1, y: 1))

        #expect(tiles.cachedTile(key) == nil)
        #expect(await tiles.load([key]).isEmpty)
        await tiles.load([key]) { _ in Issue.record("no tile is drawn in sample mode") }
        #expect(await tiles.refresh() == RouteTileRefresh.none)
        #expect(await tiles.checkDeletions() == false)
        await tiles.noteHubDays([today])
        #expect(tiles.retryDate(for: [key]) == nil)
        #expect(real.calls == 0)

        sampleData.set(false)
        #expect(tiles.cachedTile(key) != nil)
        #expect(await tiles.load([key]) == [key])
        #expect(await tiles.refresh().tilesAllowed)
        #expect(await tiles.checkDeletions())
        #expect(real.calls == 4)
    }
}

/// A tile source that holds every tile and allows drawing; counts every call.
private final class RecordingTiles: RouteTileProviding, Sendable {
    let counter = Counter()
    var calls: Int { counter.count }

    func cachedTile(_ key: RouteTileKey) -> RouteTile? {
        counter.add()
        return RouteTile(key: key, segments: Data())
    }

    func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] {
        counter.add()
        return keys
    }

    func refresh() async -> RouteTileRefresh {
        counter.add()
        return RouteTileRefresh(tilesAllowed: true, pending: [])
    }

    func checkDeletions() async -> Bool {
        counter.add()
        return true
    }

    func noteHubDays(_ days: Set<LocalDay>) async { counter.add() }
    func retryDate(for keys: [RouteTileKey]) -> Date? {
        counter.add()
        return nil
    }

    func trimMemory() {}
}

// MARK: - Fakes

private extension LocalDay {
    /// The UTC date of `instant` (the sample uses offset 0 in these tests).
    init?(utcInstant instant: Date) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = calendar.dateComponents([.year, .month, .day], from: instant)
        self.init(year: parts.year ?? 0, month: parts.month ?? 0, day: parts.day ?? 0)
    }
}

private final class Counter: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func add() { value.withLock { $0 += 1 } }
}

/// An owner's history with no days; counts its reads.
private struct StubHistory: HistoryReading {
    let counter = Counter()
    var reads: Int { counter.count }

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        counter.add()
        return HistoryValue(value: [], origin: .hub, fetchedAt: Date())
    }

    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> {
        counter.add()
        return HistoryValue(value: DayDetail(date: date, points: []), origin: .hub, fetchedAt: Date())
    }

    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        counter.add()
        return HistoryValue(value: TrackSet(period: period, level: level, days: []), origin: .hub, fetchedAt: Date())
    }

    func clipRuleChanges() -> AsyncStream<Int64> {
        AsyncStream { continuation in
            continuation.yield(5)
            continuation.finish()
        }
    }
    func clipCircles() async throws -> [ZoneCircle] { [] }
    func invalidate(after target: DeletionTarget) async {}
    func dayDeletions() async throws -> [LocalDay: Int64] { [LocalDay("2026-11-20")!: 4] }
}

private struct RecordingSink: PointSink {
    let counter = Counter()
    var commits: Int { counter.count }

    func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        counter.add()
        return PointSinkReceipt(stored: points.count)
    }

    func ackedSeq(installID: UUID) async throws -> Int { 0 }

    func raiseFloor(installID: UUID, ackedThrough: Int) async throws -> PointSinkReceipt {
        counter.add()
        return PointSinkReceipt()
    }
}

private struct RecordingOutbox: Outbox {
    let counter = Counter()
    var flushes: Int { counter.count }

    func flush() async { counter.add() }
    func status() async throws -> OutboxStatus { OutboxStatus() }
    func statusUpdates() -> AsyncStream<OutboxStatus> { AsyncStream { $0.finish() } }
}

private struct RecordingZones: ZoneStoring {
    let counter = Counter()
    var list: [Zone] = []
    var writes: Int { counter.count }

    func zones() async throws -> [Zone] { list }
    func save(_ zone: Zone) async throws { counter.add() }
    func remove(id: UUID) async throws { counter.add() }

    func updates() -> AsyncStream<[Zone]> {
        let list = list
        return AsyncStream { $0.yield(list) }
    }
}

/// A history whose every read flips the switch to `to` before it returns one stale day.
private struct SwitchingHistory: HistoryReading {
    let sampleData: SampleDataSwitch
    let to: Bool

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        sampleData.set(to)
        return HistoryValue(value: [], origin: .hub, fetchedAt: Date())
    }

    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> {
        sampleData.set(to)
        return HistoryValue(value: DayDetail(date: date, points: []), origin: .hub, fetchedAt: Date())
    }

    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        sampleData.set(to)
        let stale = DayTrack(date: LocalDay("2026-01-01")!, lines: [])
        return HistoryValue(value: TrackSet(period: period, level: level, days: [stale]), origin: .hub, fetchedAt: Date())
    }

    func clipCircles() async throws -> [ZoneCircle] { [] }
    func invalidate(after target: DeletionTarget) async {}
}

private struct RecordingDeletions: DeletionCoordinator {
    let counter = Counter()
    var pendingDay: LocalDay?
    var deletes: Int { counter.count }

    func delete(_ target: DeletionTarget) async throws -> DeletionTicket {
        counter.add()
        return DeletionTicket(id: DeletionID(rawValue: 1), target: target, localDeleted: 0)
    }

    func state(of id: DeletionID) async throws -> DeletionState { .pending(localDeleted: 0) }
    func updates(for id: DeletionID) -> AsyncStream<DeletionState> { AsyncStream { $0.finish() } }
    func pending() async throws -> [DeletionTicket] {
        pendingDay.map { [DeletionTicket(id: DeletionID(rawValue: 2), target: .day($0), localDeleted: 0)] } ?? []
    }
    func refusedDays() async throws -> [DeletionTicket] { try await pending() }
}
