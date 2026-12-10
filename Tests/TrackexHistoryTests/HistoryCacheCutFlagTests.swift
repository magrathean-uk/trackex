import Foundation
import Testing
import TrackexCore
@testable import TrackexHistory

/// APP-01: the scrub's cut flags survive the history cache, so trip marks do not come back on an offline reload; an
/// older cache without them reads as no flags, and the flags never reach the wire form.
@Suite("History cache cut flags")
struct HistoryCacheCutFlagTests {
    private func point(_ seconds: Double, cutBefore: Bool = false, cutAfter: Bool = false) -> Point {
        var p = Point(
            timestamp: Date(timeIntervalSince1970: 1_780_000_000 + seconds), utcOffsetMinutes: 0, latitude: 51,
            longitude: 0.001 * seconds, altitude: nil, horizontalAccuracy: 5, speed: 2, course: -1, source: .phone)
        p.cutBefore = cutBefore
        p.cutAfter = cutAfter
        return p
    }

    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("cutflags-\(UUID().uuidString)")
    }

    @Test("Cut flags are saved and read back")
    func roundTrip() throws {
        let dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = HistoryDiskCache(directory: dir)
        let key = CacheKey.day(LocalDay(year: 2026, month: 5, day: 30)!)
        let points = [point(0, cutAfter: true), point(10, cutBefore: true), point(20)]
        let entry = CacheEntry(
            key: key, fetchedAt: Date(), pages: [PageRecord(cursor: nil, etag: nil, requestedAt: Date(), items: points, next: nil)])
        #expect(cache.save(entry))
        let loaded = try #require(cache.load(key, as: Point.self))
        #expect(loaded.items.map(\.cutAfter) == [true, false, false])
        #expect(loaded.items.map(\.cutBefore) == [false, true, false])
    }

    @Test("An older cache without flags reads as no flags")
    func olderCache() throws {
        let dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = HistoryDiskCache(directory: dir)
        let key = CacheKey.day(LocalDay(year: 2026, month: 5, day: 30)!)
        // The wire form is what 1.0.0 wrote for each cached point.
        let old = try JSONEncoder().encode(point(0))
        let json = #"{"key":\#(String(decoding: try JSONEncoder().encode(key), as: UTF8.self)),"fetchedAt":0,"#
            + #""pages":[{"requestedAt":0,"items":[\#(String(decoding: old, as: UTF8.self))]}]}"#
        try json.data(using: .utf8)!.write(to: dir.appendingPathComponent(key.fileName))
        let loaded = try #require(cache.load(key, as: Point.self))
        #expect(loaded.items.count == 1)
        #expect(!loaded.items[0].cutBefore && !loaded.items[0].cutAfter)
    }

    @Test("The wire form carries no cut flags")
    func wireForm() throws {
        let text = String(decoding: try JSONEncoder().encode(point(0, cutBefore: true, cutAfter: true)), as: UTF8.self)
        #expect(!text.contains("cut"))
    }
}
