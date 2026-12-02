import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHistory

@Suite struct HistoryStoreTests {
    @Test func notModifiedReusesTheCache() async throws {
        let rig = try Rig()
        await rig.hub.setDays([.init(nil, [summary(day1), summary(day2)], nil, "d-1")])
        let first = try await rig.history.days(from: day1, to: day10)
        #expect(first.origin == .hub)
        #expect(first.value.map(\.date) == [day1, day2])

        rig.clock.advance()
        let second = try await rig.history.days(from: day1, to: day10)
        #expect(second.origin == .hub)
        #expect(second.value == first.value)
        #expect(second.fetchedAt == rig.clock.now)

        // A relaunch reads the cache from disk and still sends the tag.
        let third = try await rig.relaunched().days(from: day1, to: day10)
        #expect(third.value == first.value)
        let requests = await rig.hub.requests
        #expect(requests.map(\.ifNoneMatch) == [nil, "d-1", "d-1"])
    }

    @Test func aChangedReplyReplacesTheCache() async throws {
        let rig = try Rig()
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "d-1")])
        _ = try await rig.history.days(from: day1, to: day10)
        await rig.hub.setDays([.init(nil, [summary(day1), summary(day2)], nil, "d-2")])
        let second = try await rig.history.days(from: day1, to: day10)
        #expect(second.value.map(\.date) == [day1, day2])
        await rig.hub.setFailure(.unreachable)
        #expect(try await rig.history.days(from: day1, to: day10).value.map(\.date) == [day1, day2])
    }

    @Test func anUnreachableHubReturnsCachedDataMarkedStale() async throws {
        let rig = try Rig()
        await rig.hub.setTracks(.all, level: 3, [.init(nil, [straightTrack(day10)], nil, "t-1")])
        await rig.hub.setDay(day10, [.init(nil, walk(on: day10), nil, "p-1")])
        let tracks = try await rig.history.tracks(period: .all, level: 3)
        let detail = try await rig.history.day(day10)
        let fetchedAt = rig.clock.now

        rig.clock.advance(60)
        await rig.hub.setFailure(.unreachable)
        let staleTracks = try await rig.history.tracks(period: .all, level: 3)
        #expect(staleTracks.origin == .cache)
        #expect(staleTracks.value == tracks.value)
        #expect(staleTracks.fetchedAt == fetchedAt)
        let staleDetail = try await rig.relaunched().day(day10)
        #expect(staleDetail.origin == .cache)
        #expect(staleDetail.value == detail.value)

        await rig.hub.setFailure(.server)
        #expect(try await rig.history.tracks(period: .all, level: 3).origin == .cache)
    }

    @Test func aRevokedPairingOrChangedCertificateStillServesTheCache() async throws {
        let rig = try Rig()
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "d-1")])
        let first = try await rig.history.days(from: day1, to: day10)
        let causes: [(ScriptedHub.Failure, HistoryCacheCause)] = [
            (.unauthorized, .unauthorized), (.pinMismatch, .pinMismatch), (.notPaired, .notPaired),
            (.unreachable, .unreachable), (.server, .unreachable)
        ]
        for (failure, cause) in causes {
            await rig.hub.setFailure(failure)
            let served = try await rig.history.days(from: day1, to: day10)
            #expect(served.origin == .cache)
            #expect(served.value == first.value)
            #expect(await rig.history.lastCacheCause == cause)
            #expect(cause.needsPairing == (cause != .unreachable))
            #expect(served.cacheCause == cause)
        }
        await rig.hub.setFailure(nil)
        #expect(try await rig.history.days(from: day1, to: day10).origin == .hub)
        #expect(await rig.history.lastCacheCause == nil)
        await rig.hub.setFailure(.malformed)
        await #expect(throws: HubError.malformedReply) { try await rig.history.days(from: day1, to: day10) }
    }

    @Test func aSlowHubReturnsTheCacheAtTheDeadline() async throws {
        let rig = try Rig(cacheDeadline: .milliseconds(50))
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "d-1")])
        let first = try await rig.history.days(from: day1, to: day10)
        await rig.hub.stall()
        let slow = try await rig.history.days(from: day1, to: day10)
        #expect(slow.origin == .cache)
        #expect(slow.value == first.value)
        #expect(slow.fetchedAt == first.fetchedAt)
    }

    @Test func aHubThatAnswersAfterTheDeadlineIsSlowNotUnreachable() async throws {
        let rig = try Rig(cacheDeadline: .milliseconds(50))
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "d-1")])
        _ = try await rig.history.days(from: day1, to: day10)
        await rig.hub.delayReplies(to: nil, by: .milliseconds(400))
        let slow = try await rig.history.days(from: day1, to: day10)
        #expect(slow.origin == .cache)
        #expect(slow.cacheCause == .slow)
        #expect(!HistoryCacheCause.slow.needsPairing)
        #expect(HistoryCacheCause.slow.mapCaption == "Showing saved map while the hub catches up")

        await rig.hub.delayReplies(to: nil, by: .zero)
        await rig.hub.setFailure(.unreachable)
        let down = try await rig.history.days(from: day1, to: day10)
        #expect(down.cacheCause == .unreachable)
        #expect(HistoryCacheCause.unreachable.mapCaption == "Offline: showing cached history")
    }

    @Test func aNotPairedHubWithoutACacheThrows() async throws {
        let rig = try Rig()
        await rig.hub.setFailure(.notPaired)
        await #expect(throws: HubError.notPaired) { try await rig.history.days(from: day1, to: day10) }
    }

    @Test func theDeadlineOnlyBoundsTheFirstReply() async throws {
        let rig = try Rig(cacheDeadline: .milliseconds(60))
        await rig.hub.setDays([.init(nil, [summary(day1)], "c1", "d-1"), .init("c1", [summary(day2)], nil, "d-2")])
        let first = try await rig.history.days(from: day1, to: day10)
        #expect(first.value.map(\.date) == [day1, day2])

        // The hub's pages change and the second page takes longer than the deadline: the read waits for it.
        await rig.hub.setDays([.init(nil, [summary(day1)], "c1", "d-3"), .init("c1", [summary(day10)], nil, "d-4")])
        await rig.hub.delayReplies(to: "c1", by: .milliseconds(250))
        rig.clock.advance()
        let second = try await rig.history.days(from: day1, to: day10)
        #expect(second.origin == .hub)
        #expect(second.value.map(\.date) == [day1, day10])
        #expect(await rig.history.lastCacheCause == nil)

        // The cache now holds the new pages.
        await rig.hub.setFailure(.unreachable)
        #expect(try await rig.history.days(from: day1, to: day10).value.map(\.date) == [day1, day10])
    }

    @Test func aHubWithNoFirstReplyReturnsTheCacheAtTheDeadline() async throws {
        let rig = try Rig(cacheDeadline: .milliseconds(50))
        await rig.hub.setDays([.init(nil, [summary(day1)], "c1", "d-1"), .init("c1", [summary(day2)], nil, "d-2")])
        let first = try await rig.history.days(from: day1, to: day10)
        await rig.hub.delayReplies(to: nil, by: .seconds(30))
        let started = ContinuousClock.now
        let slow = try await rig.history.days(from: day1, to: day10)
        #expect(slow.origin == .cache)
        #expect(slow.value == first.value)
        #expect(await rig.history.lastCacheCause == .slow)
        #expect(slow.cacheCause == .slow)
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func aSlowHubWithoutACacheIsWaitedFor() async throws {
        let rig = try Rig(cacheDeadline: .milliseconds(20))
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "d-1")])
        await rig.hub.hold()
        async let read = rig.history.days(from: day1, to: day10)
        await rig.hub.waitUntilParked(1)
        try await Task.sleep(for: .milliseconds(100))
        await rig.hub.release()
        let result = try await read
        #expect(result.origin == .hub)
        #expect(result.value.map(\.date) == [day1])
    }

    @Test func anUnreachableHubWithoutACacheThrows() async throws {
        let rig = try Rig()
        await rig.hub.setFailure(.unreachable)
        await #expect(throws: HubError.unreachable) { try await rig.history.days(from: day1, to: day10) }
    }

    @Test func aRefusalIsNotServedFromTheCache() async throws {
        let rig = try Rig()
        await rig.hub.setDays([.init(nil, [summary(day1)], "c1", "d-1"), .init("c1", [summary(day2)], nil, "d-2")])
        _ = try await rig.history.days(from: day1, to: day10)
        await rig.hub.rejectCursor("c1", always: true)
        await #expect(throws: HubError.rejected(status: 400, code: "invalid_cursor", message: "cursor not issued for this query")) {
            try await rig.history.days(from: day1, to: day10)
        }
    }

    @Test func aMultiPageResponseIsAssembledWhole() async throws {
        let rig = try Rig()
        await rig.hub.setDays([
            .init(nil, [summary(day1)], "c1", "d-1"), .init("c1", [summary(day2)], "c2", "d-2"), .init("c2", [summary(day10)], nil, "d-3")
        ])
        let points = walk(on: day2)
        await rig.hub.setDay(day2, [.init(nil, Array(points[..<10]), "p1", "p-1"), .init("p1", Array(points[10...]), nil, "p-2")])
        await rig.hub.setTracks(.year(2026), level: 0, [
            .init(nil, [straightTrack(day1)], "t1", "t-1"), .init("t1", [straightTrack(day10)], nil, "t-2")
        ])

        #expect(try await rig.history.days(from: day1, to: day10).value.map(\.date) == [day1, day2, day10])
        #expect(try await rig.history.day(day2).value.points == points)
        #expect(try await rig.history.tracks(period: .year(2026), level: 0).value.days.map(\.date) == [day1, day10])

        // Only the middle page changed: the others answer 304 and the whole is still assembled.
        await rig.hub.clearRequests()
        await rig.hub.setDays([
            .init(nil, [summary(day1)], "c1", "d-1"), .init("c1", [summary(day2, distance: 900)], "c2", "d-2b"),
            .init("c2", [summary(day10)], nil, "d-3")
        ])
        let again = try await rig.history.days(from: day1, to: day10)
        #expect(again.value.map(\.date) == [day1, day2, day10])
        #expect(again.value[1].distanceMetres == 900)
        let requests = await rig.hub.requests
        #expect(requests.map(\.cursor) == [nil, "c1", "c2"])
        #expect(requests.map(\.ifNoneMatch) == ["d-1", "d-2", "d-3"])
    }

    @Test func anInvalidCursorRestartsFromTheFirstPageOnce() async throws {
        let rig = try Rig()
        await rig.hub.setDays([.init(nil, [summary(day1)], "c1", "d-1"), .init("c1", [summary(day2)], nil, "d-2")])
        _ = try await rig.history.days(from: day1, to: day10)
        await rig.hub.clearRequests()
        await rig.hub.rejectCursor("c1")
        let value = try await rig.history.days(from: day1, to: day10)
        #expect(value.value.map(\.date) == [day1, day2])
        let requests = await rig.hub.requests
        #expect(requests.map(\.cursor) == [nil, "c1", nil, "c1"])
        #expect(requests.map(\.ifNoneMatch) == ["d-1", "d-2", nil, nil])
    }

    @Test func aNotModifiedReplyToAnUntaggedRequestIsMalformed() async throws {
        let rig = try Rig()
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "d-1")])
        await rig.hub.answerNotModifiedAlways()
        await #expect(throws: HubError.malformedReply) { try await rig.history.days(from: day1, to: day10) }
    }

    @Test func equalTimeWatchInstallsRemainAlongsideOldHubDetail() async throws {
        let rig = try Rig(clock: TestClock(noon(day2) + 3600))
        let a = UUID(), b = UUID()
        var point = makePoint(noon(day2), metresNorth: 0)
        point.source = .watch
        await rig.hub.setDay(day2, [.init(nil, [point], nil, "p-1")])
        for id in [a, b] {
            _ = try await rig.store.pointSink.commit([point], origin: .watch(WatchBatchKey(installID: id, seq: 1)), endOfStream: true)
        }
        let points = try await rig.history.day(day2).value.points
        #expect(points.count == 3)
        #expect(Set(points.compactMap(\.uploadDeviceID)) == Set([a.uuidString, b.uuidString]))
        let early = [points.first { $0.uploadDeviceID == a.uuidString }!]
        let late = [points.first { $0.uploadDeviceID == b.uuidString }!]
        #expect(HistoryStore.pendingUnion(early: early, late: late, undone: []).count == 2)
    }

    @Test func pendingPointsMergeIntoTheirDay() async throws {
        let clock = TestClock(noon(day2) + 3600)
        let rig = try Rig(clock: clock)
        let uploaded = walk(on: day2, count: 5)
        await rig.hub.setDay(day2, [.init(nil, uploaded, nil, "p-1")])
        let later = (0..<3).map { makePoint(noon(day2) + 600 + Double($0) * 30, metresNorth: 1000 + Double($0) * 30) }
        // One pending point repeats an uploaded key; one belongs to another day.
        let pending = [uploaded[4]] + later + [makePoint(noon(day10), metresNorth: 0)]
        _ = try await rig.store.pointSink.commit(pending, origin: .phone, endOfStream: true)

        let detail = try await rig.history.day(day2)
        #expect(detail.value.points == uploaded + later)

        await rig.hub.setFailure(.unreachable)
        let offline = try await rig.history.day(day2)
        #expect(offline.origin == .cache)
        #expect(offline.value.points == uploaded + later)
    }

}

extension HistoryStoreTests {
    @Test func recoveryHoldAndLaterOfflineReadDoNotReturnPreRecoverySavedDays() async throws {
        let rig = try Rig()
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "before-recovery")])
        #expect(try await rig.history.days(from: day1, to: day10).value.count == 1)
        #expect(await rig.history.savedDays(from: day1, to: day10)?.value.count == 1)
        let held = HubError.server(status: 503, code: "history_unavailable")
        await rig.hub.setFailure(.recoveryHeld)
        await #expect(throws: held) { try await rig.history.days(from: day1, to: day10) }
        await rig.hub.markManagedHistoryKnown()
        await rig.hub.setFailure(.unreachable)
        let relaunched = rig.relaunched()
        #expect(await relaunched.savedDays(from: day1, to: day10) == nil)
        await #expect(throws: held) { try await relaunched.days(from: day1, to: day10) }
    }

    @Test func verifiedRecoveryReadsFreshPagesWithoutAnOldValidator() async throws {
        let rig = try Rig()
        await rig.hub.setDays([.init(nil, [summary(day1)], nil, "old-tag")])
        _ = try await rig.history.days(from: day1, to: day10)
        let current = HubRecoveryPosition(identity: "synthetic-hub", generation: 2, revision: 11)
        await rig.hub.setRecoveryPosition(current)
        await rig.hub.setDays([.init(nil, [summary(day2)], "next", "new"), .init("next", [summary(day10)], nil, "last")])
        let live = try await rig.history.days(from: day1, to: day10)
        #expect(live.value.map(\.date) == [day2, day10])
        #expect(await rig.hub.observedRecoveryPositions == [current, current])
        #expect(await rig.hub.requests.suffix(2).allSatisfy { $0.ifNoneMatch == nil })
        #expect(await rig.history.savedDays(from: day1, to: day10) == nil)
    }

    @Test func aDayReadsOnlyItsOwnPendingPoints() async throws {
        let rig = try Rig(clock: TestClock(noon(day2) + 3600))
        await rig.hub.setDay(day2, [.init(nil, [], nil, "p-1")])
        let mine = walk(on: day2, count: 3)
        let before = walk(on: day1, count: 2)
        let after = walk(on: day10, count: 4)
        _ = try await rig.store.pointSink.commit(before + mine + after, origin: .phone, endOfStream: true)
        #expect(try await rig.history.day(day2).value.points == mine)
        #expect(try await rig.store.pendingPoints(on: day2) == mine)
        #expect(try await rig.store.pendingPoints(on: day10).count == 4)
    }

    @Test func clipCirclesAreTheZonesOnlySinceTombstonesAreAppliedToTheValues() async throws {
        let rig = try Rig()
        let zone = ZoneCircle(centre: coordinate(north: 5000), radiusMetres: 150)
        try await rig.store.zoneStore.save(Zone(id: UUID(), name: "Z", circle: zone))
        _ = try await rig.store.deleteLocally(.day(day1))
        _ = try await rig.store.deleteLocally(.area(deletedCircle))
        #expect(try await rig.history.clipCircles() == [zone])
    }

    @Test func circleClipCutsAtTheRimAndKeepsTheOutsideParts() {
        let line = [coordinate(north: 0), coordinate(north: 600)]
        let pieces = CircleClip.outside(line, circle: deletedCircle)
        #expect(pieces.count == 2)
        #expect(abs(pieces[0][1].latitude - north(200)) < 1e-9)
        #expect(abs(pieces[1][0].latitude - north(400)) < 1e-9)
        #expect(CircleClip.outside(pieces[0], circle: deletedCircle) == [pieces[0]], "clipping again changes nothing")
        // A line that starts inside keeps only its outside tail; one wholly inside vanishes.
        #expect(CircleClip.outside([coordinate(north: 300), coordinate(north: 600)], circle: deletedCircle).count == 1)
        #expect(CircleClip.outside([coordinate(north: 250), coordinate(north: 350)], circle: deletedCircle).isEmpty)
        // A line that misses the circle is unchanged.
        let away = [coordinate(north: 1000), coordinate(north: 1600)]
        #expect(CircleClip.outside(away, circle: deletedCircle) == [away])
    }
}

@Suite struct HistoryPartialTracksTests {
    /// #96: a partial tracks reply is shown marked incomplete, with the days it left out filled in from the saved
    /// complete reply, and never replaces it, so offline (also after a relaunch) the complete history is still
    /// there; the next read asks again.
    @Test func aPartialTracksReplyNeverReplacesTheSavedCompleteReply() async throws {
        let rig = try Rig()
        await rig.hub.setTracks(.all, level: 3, [.init(nil, [straightTrack(day1)], "c2", "t-1"),
                                                 .init("c2", [straightTrack(day10)], nil, "t-2")])
        let complete = try await rig.history.tracks(period: .all, level: 3)
        #expect(complete.value.days.map(\.date) == [day1, day10])
        #expect(!complete.incomplete)

        await rig.hub.setTracks(.all, level: 3, [.init(nil, [straightTrack(day2), straightTrack(day10)], nil, "")], partial: true)
        let partial = try await rig.history.tracks(period: .all, level: 3)
        #expect(partial.origin == .hub)
        #expect(partial.incomplete)
        #expect(partial.value.days.map(\.date) == [day1, day2, day10], "day 1 comes from the saved reply")

        await rig.hub.setFailure(.unreachable)
        let offline = try await rig.history.tracks(period: .all, level: 3)
        #expect(offline.origin == .cache)
        #expect(!offline.incomplete)
        #expect(offline.value.days.map(\.date) == [day1, day10])
        #expect(try await rig.relaunched().tracks(period: .all, level: 3).value.days.map(\.date) == [day1, day10])

        // Retried on the next read; a complete reply is saved again.
        await rig.hub.setFailure(nil)
        await rig.hub.setTracks(.all, level: 3, [.init(nil, [straightTrack(day1), straightTrack(day2), straightTrack(day10)], nil, "t-3")])
        let retried = try await rig.history.tracks(period: .all, level: 3)
        #expect(!retried.incomplete)
        #expect(retried.value.days.map(\.date) == [day1, day2, day10])
    }

    /// Review rv-r3 medium 3: days filled in from the saved reply keep its read time and fresh days keep theirs,
    /// so a purge confirmed between the two cuts the saved day's crossing but not a crossing recorded since.
    @Test func filledDaysKeepTheirOwnReadTime() async throws {
        let rig = try Rig()
        await rig.hub.setTracks(.all, level: 3, [.init(nil, [straightTrack(day1)], nil, "t-1")])
        let savedAt = try await rig.history.tracks(period: .all, level: 3).fetchedAt
        let area = PurgedArea(circle: deletedCircle, deletedAt: savedAt.addingTimeInterval(60),
                              confirmedAt: savedAt.addingTimeInterval(60))
        rig.clock.advance(120)
        await rig.hub.setTracks(.all, level: 3, [.init(nil, [straightTrack(day2)], nil, "")], partial: true)
        let value = try await rig.history.tracks(period: .all, level: 3)
        #expect(value.value.days.map(\.date) == [day1, day2])
        let drawn = PurgedArea.clip(value.value.days, fetchedAt: value.fetchedAt, dayFetchedAt: value.dayFetchedAt, areas: [area])
        let lines = Dictionary(uniqueKeysWithValues: drawn.map { ($0.date, $0.lines) })
        #expect(lines[day1]?.count == 2, "the saved crossing is cut by the purge confirmed after it was read")
        #expect(lines[day2]?.count == 1, "the fresh crossing is left whole")
    }
}
