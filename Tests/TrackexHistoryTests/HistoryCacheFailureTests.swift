import Foundation
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexHistory

/// The saved replies when the disk fails, when nothing changed, and when nothing is deleted.
@Suite struct HistoryCacheFailureTests {
    private struct Fixture {
        let clock = TestClock()
        let hub = ScriptedHub()
        let directory = TempDirectory()
        let fault = FaultDisk()
        let store: PhoneStore

        init() throws { store = try PhoneStore.inMemory(clock: clock.function) }

        func history(_ disk: CacheDisk) -> HistoryStore {
            HistoryStore(
                hub: hub, store: store, cacheDirectory: directory.url, disk: disk, clock: clock.function,
                cacheDeadline: .seconds(60))
        }

        var cache: HistoryDiskCache { HistoryDiskCache(directory: directory.url) }
    }

    private let all = CacheKey(period: .all, level: 3)
    private let range = CacheKey.days(from: day1, to: day10)

    /// Day 1, day 10, the days list and the whole history saved, the hub then out of reach.
    private func save(_ fixture: Fixture, _ history: HistoryStore) async throws {
        for day in [day1, day10] {
            await fixture.hub.setDay(day, [.init(nil, walk(on: day), nil, "p-\(day)")])
            _ = try await history.day(day)
        }
        await fixture.hub.setDays([.init(nil, [summary(day1), summary(day10)], nil, "d-1")])
        _ = try await history.days(from: day1, to: day10)
        await fixture.hub.setTracks(.all, level: 3, [.init(nil, [straightTrack(day1), straightTrack(day10)], nil, "t-1")])
        _ = try await history.tracks(period: .all, level: 3)
        await fixture.hub.setFailure(.unreachable)
        fixture.clock.set(noon(deletionDay))
    }

    private func writes(_ fixture: Fixture, _ key: CacheKey) -> Int {
        fixture.fault.written.filter { $0 == key.fileName }.count
    }

    // MARK: Unchanged offline reads

    @Test func anUnchangedReplyOfManyDaysIsNotWrittenAgain() async throws {
        let fixture = try Fixture()
        let history = fixture.history(fixture.fault.disk)
        try await save(fixture, history)
        let before = (writes(fixture, range), writes(fixture, all), writes(fixture, .day(day1)))

        for reader in [history, fixture.history(fixture.fault.disk)] {
            #expect(try await reader.days(from: day1, to: day10).value.map(\.date) == [day1, day10])
            #expect(try await reader.tracks(period: .all, level: 3).value.days.map(\.date) == [day1, day10])
        }
        #expect(writes(fixture, range) == before.0)
        #expect(writes(fixture, all) == before.1)
        // A one-day file is written on every read: that is its last use.
        _ = try await history.day(day1)
        #expect(writes(fixture, .day(day1)) == before.2 + 1)
    }

    @Test func aScrubbedOrMissingReplyIsStillWritten() async throws {
        let fixture = try Fixture()
        let history = fixture.history(fixture.fault.disk)
        try await save(fixture, history)
        await history.stop()
        _ = try await fixture.store.deleteLocally(.day(day1))
        let before = writes(fixture, range)

        #expect(try await fixture.history(fixture.fault.disk).days(from: day1, to: day10).value.map(\.date) == [day10])
        #expect(fixture.cache.load(range, as: DaySummaryRecord.self)?.items.map(\.date) == [day10])
        #expect(writes(fixture, range) >= before + 1)

        let entry = try #require(fixture.cache.load(range, as: DaySummaryRecord.self))
        fixture.cache.remove(range)
        var order = HistoryCacheReadOrder()
        let sequence = order.begin(range)
        _ = order.save(entry, origin: .cache, sequence: sequence, cache: fixture.cache) { $0 }
        #expect(fixture.cache.load(range, as: DaySummaryRecord.self)?.items.map(\.date) == [day10])
    }

    @Test func anOlderFallbackNeitherReplacesNorRewritesANewerSave() async throws {
        let fixture = try Fixture()
        let history = fixture.history(fixture.fault.disk)
        try await save(fixture, history)
        await fixture.hub.setFailure(nil)
        await fixture.hub.hold()
        let older = Task { try await history.days(from: day1, to: day10) }
        await fixture.hub.waitUntilParked(1)
        await fixture.hub.pass()
        await fixture.hub.setDays([.init(nil, [summary(day1), summary(day2)], nil, "d-2")])
        _ = try await history.days(from: day1, to: day10)
        let saved = writes(fixture, range)
        await fixture.hub.setFailure(.unreachable)
        await fixture.hub.release()

        #expect(try await older.value.value.map(\.date) == [day1, day2])
        #expect(writes(fixture, range) == saved)
        let reopened = try await fixture.history(CacheDisk()).days(from: day1, to: day10)
        #expect(reopened.value.map(\.date) == [day1, day2])
    }

    // MARK: A scrub that cannot finish

    enum Fault: Sendable { case listing, rewriteAndRemoval, locked, unreadableAndRemoval, mark }

    @Test(arguments: [Fault.listing, .rewriteAndRemoval, .locked, .unreadableAndRemoval, .mark])
    func aScrubThatCannotFinishStaysDueUntilARetryDoes(fault: Fault) async throws {
        let fixture = try Fixture()
        let history = fixture.history(fixture.fault.disk)
        try await save(fixture, history)
        let dayFile = CacheKey.day(day1).fileName
        fixture.fault.fail { operation, url in
            let name = url.lastPathComponent
            let failing = switch fault {
            case .listing: operation == .list
            case .rewriteAndRemoval: name == dayFile && (operation == .write || operation == .remove)
            case .locked: name == dayFile && operation == .read
            case .unreadableAndRemoval: name == dayFile && (operation == .read || operation == .remove)
            case .mark: name == "scrubbed-deletions" && operation == .write
            }
            guard failing else { return nil }
            return CocoaError(fault == .locked ? .fileReadNoPermission : .fileWriteUnknown)
        }
        _ = try await fixture.store.deleteLocally(.day(day1))
        await history.scrubSavedReplies()

        #expect(fixture.cache.scrubMark().deletions.isEmpty, "no false completion")
        // The store follows deletions by itself too: wait until no run of it is between two files.
        var due = await history.savedScrubDue
        for _ in 0..<500 where !due {
            try await Task.sleep(for: .milliseconds(10))
            due = await history.savedScrubDue
        }
        #expect(due)
        if fault != .mark {
            #expect(fixture.cache.load(.day(day1), as: Point.self)?.items.count == walk(on: day1).count)
        }

        await history.stop()
        fixture.fault.heal()
        let reopened = fixture.history(CacheDisk())
        await reopened.scrubSavedReplies()
        #expect(!fixture.cache.scrubMark().deletions.isEmpty)
        #expect(fixture.cache.load(.day(day1), as: Point.self)?.items.isEmpty != false)
        #expect(fixture.cache.load(range, as: DaySummaryRecord.self)?.items.map(\.date) == [day10])
        #expect(fixture.cache.load(all, as: DayTrackRecord.self)?.items.map(\.date) == [day10])
        #expect(fixture.cache.load(.day(day10), as: Point.self)?.items == walk(on: day10))
    }

    // MARK: Nothing to scrub

    private func pages(_ points: [Point], of size: Int) -> [PageRecord<Point>] {
        stride(from: 0, to: max(points.count, 1), by: size).map { start in
            PageRecord(
                cursor: start == 0 ? nil : "\(start)", etag: "e-\(start)", requestedAt: Date(timeIntervalSince1970: noonDay1),
                items: Array(points[start..<min(start + size, points.count)]), next: nil)
        }
    }

    private func storage(_ pages: [PageRecord<Point>]) -> [UnsafeRawPointer?] {
        pages.map { page in page.items.withUnsafeBufferPointer { $0.baseAddress.map { UnsafeRawPointer($0) } } }
    }

    @Test(arguments: [0, 1, 999, 1_000, 1_001, 2_000, 9_999, 10_000])
    func withNothingDeletedThePagesAreNotRebuilt(count: Int) {
        var points = walk(on: day1, count: count)
        if count > 1 {
            points[0].cutAfter = true
            points[count - 1].cutBefore = true
        }
        let original = pages(points, of: 1_000)
        let scrubbed = TombstoneScrub(tombstones: []).detail(original)
        #expect(scrubbed == original)
        #expect(storage(scrubbed) == storage(original), "the same item buffers, not copies")
    }

    @Test func aDeletionStillCutsAcrossPages() {
        let scrub = TombstoneScrub(tombstones: [HistoryTombstone(
            target: .area(deletedCircle), deletedAt: Date(timeIntervalSince1970: noon(deletionDay)), confirmedAt: nil)])
        // Indices 7 to 13 lie in the circle: the cut spans the boundary between the first two pages.
        let points = walk(on: day1)
        let kept = scrub.detail(pages(points, of: 10))
        let inside = ZoneSet(circles: [deletedCircle])
        let items = kept.flatMap(\.items)
        #expect(items.map(\.timestamp) == points.filter { !inside.contains($0) }.map(\.timestamp))
        let after = items.firstIndex { $0.breakBefore }
        #expect(after.map { items[$0].cutBefore && items[$0 - 1].cutAfter } == true)
        #expect(scrub.detail(kept).flatMap(\.items) == items, "cut flags survive a second pass")
    }
}
