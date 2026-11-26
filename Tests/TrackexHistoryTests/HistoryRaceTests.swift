import Foundation
import Testing
import TrackexCore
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
