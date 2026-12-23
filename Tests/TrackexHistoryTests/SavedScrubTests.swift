import Foundation
import Testing
import TrackexCore
import TrackexImport
import TrackexStore
@testable import TrackexHistory

/// What is deleted on the phone leaves the saved files without any screen reading them again.
@Suite struct SavedScrubTests {
    private func files(of rig: Rig) -> HistoryDiskCache { HistoryDiskCache(directory: rig.directory.url) }

    /// The deletions are followed in the background: waits for `condition`, for a few seconds at most.
    private func settles(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func saveDays(_ rig: Rig) async throws {
        for day in [day1, day2, day10] {
            await rig.hub.setDay(day, [.init(nil, walk(on: day), nil, "p-\(day)")])
            _ = try await rig.history.day(day)
        }
        await rig.hub.setTracks(.all, level: 3, [
            .init(nil, [straightTrack(day1), straightTrack(day2), straightTrack(day10)], nil, "t-1")
        ])
        _ = try await rig.history.tracks(period: .all, level: 3)
        await rig.hub.setFailure(.unreachable)
        rig.clock.set(noon(deletionDay))
    }

    @Test func aDeletionLeavesTheSavedFilesWithoutARead() async throws {
        let rig = try Rig()
        try await saveDays(rig)
        let cache = files(of: rig)
        #expect(cache.load(.day(day1), as: Point.self)?.items.count == walk(on: day1).count)

        _ = try await rig.store.deleteLocally(.day(day1))
        _ = try await rig.store.deleteLocally(.area(deletedCircle))

        let all = CacheKey(period: .all, level: 3)
        #expect(try await settles {
            let day2Points = cache.load(.day(day2), as: Point.self)?.items ?? walk(on: day2)
            let lines = cache.load(all, as: DayTrackRecord.self)?.items ?? [DayTrackRecord(straightTrack(day1))]
            return cache.load(.day(day1), as: Point.self)?.items.isEmpty != false
                && clear(of: deletedCircle, day2Points.map(\.coordinate))
                && !lines.contains { $0.date == day1 }
                && lines.filter { $0.date == day2 }.flatMap(\.lines).allSatisfy { clear(of: deletedCircle, $0.coordinates) }
        })
        #expect(cache.load(.day(day10), as: Point.self)?.items == walk(on: day10), "recorded after the deletion")
    }

    /// A deletion made while the app had no history store (cut short, or by an earlier version) is made up for at the
    /// next launch.
    @Test func aDeletionMissedBeforeIsTakenOutAtTheNextLaunch() async throws {
        let rig = try Rig()
        try await saveDays(rig)
        await rig.history.stop()
        _ = try await rig.store.deleteLocally(.day(day1))
        let next = rig.relaunched()
        let cache = files(of: rig)
        #expect(try await settles { cache.load(.day(day1), as: Point.self)?.items.isEmpty != false })
        await next.stop()
    }

    @Test func aDayDeletionOpensOnlyTheFilesThatCanHoldTheDay() async throws {
        let rig = try Rig()
        try await saveDays(rig)
        let cache = files(of: rig)
        // An opened file that does not decode is removed, so this one shows that it was left alone.
        let other = cache.url(.day(day2))
        try Data("not a reply".utf8).write(to: other)
        _ = try await rig.store.deleteLocally(.day(day1))
        await rig.history.scrubSavedReplies()
        #expect(cache.load(.day(day1), as: Point.self)?.items.isEmpty != false)
        #expect(try Data(contentsOf: other) == Data("not a reply".utf8))
    }

    @Test func anImportUndoLeavesTheSavedDay() async throws {
        let rig = try Rig()
        let imported = walk(on: day2).map { point in
            var point = point
            point.source = .gpx
            point.timestamp = point.timestamp.addingTimeInterval(15)
            return point
        }
        await rig.hub.setDay(day2, [.init(nil, walk(on: day2) + imported, nil, "p-1")])
        _ = try await rig.history.day(day2)
        await rig.hub.setFailure(.unreachable)
        rig.clock.set(noon(day2) + 3_600)
        _ = try await rig.store.pointSink.importing(.gpx, title: "walk.gpx")
            .commit(imported, origin: .gpx(routeID: "walk#0"), endOfStream: true)
        let run = try #require(try await rig.store.importRuns().first)
        try await rig.store.undoImport(run.id)

        let cache = files(of: rig)
        #expect(try await settles {
            cache.load(.day(day2), as: Point.self)?.items.contains { $0.source == .gpx } == false
        })
        let saved = try #require(cache.load(.day(day2), as: Point.self))
        #expect(saved.items.count == walk(on: day2).count)
        #expect(saved.pages.allSatisfy { $0.etag == nil }, "fetched whole next time: the hub may keep a point for another import")
    }

    @Test func aVerifiedManagedHubRemovesWhatWasSavedBefore() async throws {
        let rig = try Rig()
        try await saveDays(rig)
        await rig.hub.setFailure(nil)
        #expect(!files(of: rig).keys().isEmpty)
        await rig.hub.setRecoveryPosition(HubRecoveryPosition(identity: "fixture", generation: 2, revision: 10))
        _ = try await rig.history.day(day2)
        #expect(files(of: rig).keys().isEmpty)
    }

    @Test func theDaysOpenedLongestAgoGoFirst() throws {
        let directory = TempDirectory()
        let cache = HistoryDiskCache(directory: directory.url, oneDayFiles: 2)
        func save(_ key: CacheKey, usedAt seconds: TimeInterval) throws {
            let page = PageRecord<DaySummaryRecord>(cursor: nil, etag: nil, requestedAt: Date(), items: [], next: nil)
            #expect(cache.save(CacheEntry(key: key, fetchedAt: Date(), pages: [page])))
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: cache.url(key).path)
        }
        let all = CacheKey(period: .all, level: 3)
        let days: [CacheKey] = [.day(day1), CacheKey(period: .day(day2), level: 1), .day(day10)]
        try save(all, usedAt: 1)
        for (index, key) in days.enumerated() { try save(key, usedAt: 100 + Double(index)) }
        #expect(Set(cache.keys()) == [all, days[1], days[2]], "the whole history does not count")
    }

    @Test func everyFileNameGivesItsQueryBack() {
        let keys: [CacheKey] = [
            .days(from: LocalDay("0001-01-01")!, to: LocalDay("9999-12-31")!), .day(day1), CacheKey(period: .all, level: 3),
            CacheKey(period: .year(2026), level: 0), CacheKey(period: .month(year: 2026, month: 3), level: 2),
            CacheKey(period: .day(day2), level: 1)
        ]
        for key in keys { #expect(CacheKey(fileName: key.fileName) == key) }
        for name in ["scrubbed-deletions", "day-2026-13-01.json", "day-2026-03-01.txt", "notes.json"] {
            #expect(CacheKey(fileName: name) == nil)
        }
    }

    /// The hub refused the first delete and confirmed the repeated one: a reply asked for after that is shown, with
    /// what was recorded on the day since.
    @Test func aRepeatedDeletionThatWasConfirmedReplacesTheRefusedOne() {
        let start = Date(timeIntervalSince1970: noon(deletionDay))
        let refused = HistoryTombstone(target: .day(day1), deletedAt: start, confirmedAt: nil, sequence: 1)
        let repeated = HistoryTombstone(
            target: .day(day1), deletedAt: start + 60, confirmedAt: start + 120, sequence: 2)
        func shown(_ tombstones: [HistoryTombstone], askedAt: Date) -> [LocalDay] {
            let page = PageRecord(cursor: nil, etag: nil, requestedAt: askedAt, items: [DaySummaryRecord(summary(day1))], next: nil)
            return TombstoneScrub(tombstones: tombstones).days(page).items.map(\.date)
        }
        #expect(shown([refused], askedAt: start + 180).isEmpty)
        #expect(shown([refused, repeated], askedAt: start + 180) == [day1])
        #expect(shown([refused, repeated], askedAt: start + 90).isEmpty)
    }
}
