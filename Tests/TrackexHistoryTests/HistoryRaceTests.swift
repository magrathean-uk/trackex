import Foundation
import Testing
import TrackexCore
import TrackexImport
import TrackexStore
@testable import TrackexHistory

/// Reads that overlap uploads, deletions and other reads (#35, #34, #81).
@Suite struct HistoryRaceTests {
    @Test func aFailedOlderReadKeepsTheNewerSavedHistory() async throws {
        let rig = try Rig(cacheDeadline: .seconds(60))
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "d-1")])
        _ = try await rig.history.days(from: day1, to: day10)

        // The older read loads the cached copy, then waits on the hub.
        await rig.hub.hold()
        let older = Task { try await rig.history.days(from: day1, to: day10) }
        await rig.hub.waitUntilParked(1)
        // A newer read of the same range completes and saves a newer reply.
        await rig.hub.pass()
        await rig.hub.setDays([.init(nil, [summary(day1), summary(day2)], nil, "d-2")])
        let newer = try await rig.history.days(from: day1, to: day10)
        #expect(newer.value.map(\.date) == [day1, day2])
        // Then the older read fails.
        await rig.hub.setFailure(.unreachable)
        await rig.hub.release()
        #expect(try await older.value.origin == .cache)

        let offline = try await rig.history.days(from: day1, to: day10)
        #expect(offline.origin == .cache)
        #expect(offline.value.map(\.date) == [day1, day2])
    }

    @Test func anUncachedDayShowsItsPendingPointsAsPartialWhenTheHubIsOffline() async throws {
        let rig = try Rig(clock: TestClock(noon(day2) + 3600))
        let mine = walk(on: day2)
        _ = try await rig.store.pointSink.commit(mine, origin: .phone, endOfStream: true)
        _ = try await rig.store.deleteLocally(.area(deletedCircle))
        await rig.hub.setFailure(.unreachable)

        let detail = try await rig.history.day(day2)
        #expect(detail.partial)
        #expect(detail.origin == .cache)
        #expect(detail.cacheCause == .unreachable)
        let deleted = ZoneSet(circles: [deletedCircle])
        let kept = mine.filter { !deleted.contains($0) }
        #expect(!kept.isEmpty && kept.count < mine.count)
        #expect(detail.value.points.map(\.timestamp) == kept.map(\.timestamp))
        // A day with nothing on the phone either stays an error.
        await #expect(throws: HubError.unreachable) { try await rig.history.day(day10) }
    }

    @Test func aBatchAcknowledgedDuringADayReadShowsOnce() async throws {
        let rig = try Rig(clock: TestClock(noon(day2) + 3600))
        let batch = walk(on: day2)
        let operation = try await inFlightBatch(batch, rig)
        // The hub built its reply before the ingest: the day is empty there.
        await rig.hub.setDay(day2, [.init(nil, [], nil, "p-0")])
        await rig.hub.hold()
        let read = Task { try await rig.history.day(day2) }
        await rig.hub.waitUntilParked(1)
        try await rig.store.acknowledgeBatch(operation)
        await rig.hub.release()
        #expect(try await read.value.value.points == batch)
    }

    @Test func aDeletionDuringTheSameReadStillHidesItsPoints() async throws {
        let rig = try Rig(clock: TestClock(noon(day2) + 3600))
        let batch = walk(on: day2)
        let operation = try await inFlightBatch(batch, rig)
        await rig.hub.setDay(day2, [.init(nil, [], nil, "p-0")])
        await rig.hub.hold()
        let read = Task { try await rig.history.day(day2) }
        await rig.hub.waitUntilParked(1)
        try await rig.store.acknowledgeBatch(operation)
        _ = try await rig.store.deleteLocally(.area(deletedCircle))
        await rig.hub.release()
        let deleted = ZoneSet(circles: [deletedCircle])
        let kept = batch.filter { !deleted.contains($0) }
        #expect(kept.count < batch.count)
        #expect(try await read.value.value.points.map(\.timestamp) == kept.map(\.timestamp))
    }

    private func inFlightBatch(_ points: [Point], _ rig: Rig) async throws -> Int64 {
        _ = try await rig.store.pointSink.commit(points, origin: .phone, endOfStream: true)
        let operation = try #require(try await rig.store.formBatch())
        try await rig.store.markInFlight(operation.id)
        return operation.id
    }
}

/// Parks the second status check of a managed read, the one that closes it; everything else is the scripted hub's.
private actor ClosingStatusHub: HubAPI {
    let base = ScriptedHub()
    private var checks = 0
    private var parked: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?

    /// The next read's closing check is parked.
    func arm() { checks = 0 }

    func waitUntilParked() async {
        if parked != nil { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        parked?.resume()
        parked = nil
    }

    func historyStatus() async throws -> HubHistoryStatus {
        checks += 1
        if checks == 2 {
            await withCheckedContinuation {
                parked = $0
                waiter?.resume()
                waiter = nil
            }
        }
        return try await base.historyStatus()
    }

    func managedHistoryKnown() async -> Bool { await base.managedHistoryKnown() }
    func days(from start: LocalDay, to end: LocalDay, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<DaysPage> {
        try await base.days(from: start, to: end, cursor: cursor, ifNoneMatch: ifNoneMatch)
    }
    func day(_ date: LocalDay, cursor: String?, ifNoneMatch: String?) async throws -> HubResult<DayDetailPage> {
        try await base.day(date, cursor: cursor, ifNoneMatch: ifNoneMatch)
    }
    func tracks(period: TrackPeriod, level: Int, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<TracksPage> {
        try await base.tracks(period: period, level: level, cursor: cursor, ifNoneMatch: ifNoneMatch)
    }
    func pairingState() async -> PairingState { .unpaired }
    func pair(_ invitation: HubInvitation, deviceName: String) async throws -> HubCredential { throw HubError.notPaired }
    func rotate() async throws -> HubCredential { throw HubError.notPaired }
    func revoke() async throws { throw HubError.notPaired }
    func ingest(_ points: [Point], identity: UploadIdentity) async throws { throw HubError.notPaired }
    func deleteDay(_ date: LocalDay) async throws -> Int { throw HubError.notPaired }
    func deleteArea(_ circle: ZoneCircle) async throws -> Int { throw HubError.notPaired }
    func deleteKeys(source: PointSource, run: String, timestamps: [Date]) async throws -> DeleteKeysReply {
        throw HubError.notPaired
    }
}

@Suite struct HistoryClosingStatusRaceTests {
    enum Reading: Sendable { case detail, tracks, totals }

    /// An undo made while the closing check waits leaves the hub's revision as it was.
    @Test(arguments: [Reading.detail, .tracks, .totals])
    func anUndoDuringTheClosingStatusCheckIsApplied(reading: Reading) async throws {
        let clock = TestClock(noon(day2) + 3_600)
        let hub = ClosingStatusHub()
        let store = try PhoneStore.inMemory(clock: clock.function)
        let directory = TempDirectory()
        let history = HistoryStore(hub: hub, store: store, cacheDirectory: directory.url, clock: clock.function)
        let imported = walk(on: day2).map { point in
            var point = point
            point.source = .gpx
            point.timestamp = point.timestamp.addingTimeInterval(15)
            return point
        }
        _ = try await store.pointSink.importing(.gpx, title: "walk.gpx")
            .commit(imported, origin: .gpx(routeID: "walk#0"), endOfStream: true)
        let run = try #require(try await store.importRuns().first)
        await hub.base.setRecoveryPosition(HubRecoveryPosition(identity: "fixture", generation: 2, revision: 10))
        await hub.base.setDay(day2, [.init(nil, walk(on: day2) + imported, nil, "p-1")])
        await hub.base.setDays([.init(nil, [summary(day2), summary(day10)], nil, "d-1")])
        let gpxTrack = TrackLine(
            coordinates: [coordinate(north: 0), coordinate(north: 600)], source: .gpx, meanSpeed: 1, visits: 1)
        var both = straightTrack(day2)
        both.lines.append(gpxTrack)
        await hub.base.setTracks(.all, level: 3, [.init(nil, [both, straightTrack(day10)], nil, "t-1")])

        await hub.arm()
        let read = Task {
            switch reading {
            case .detail:
                let points = try await history.day(day2).value.points
                #expect(points.map(\.timestamp) == walk(on: day2).map(\.timestamp))
            case .tracks:
                let days = try await history.tracks(period: .all, level: 3).value.days
                #expect(days.map(\.date) == [day2, day10])
                #expect(days.flatMap(\.lines).map(\.source) == [.phone, .phone])
            case .totals:
                let days = try await history.days(from: day1, to: day10).value
                #expect(days.map(\.date) == [day2, day10])
                #expect(days.map(\.figuresPending) == [true, false])
            }
        }
        await hub.waitUntilParked()
        try await store.undoImport(run.id)
        await hub.release()
        try await read.value
    }
}
