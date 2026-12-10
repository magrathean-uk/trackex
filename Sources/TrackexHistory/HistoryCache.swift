import Foundation
import TrackexCore

/// One history query, as a cache file identity.
enum CacheKey: Codable, Hashable, Sendable {
    case days(from: LocalDay, to: LocalDay)
    case day(LocalDay)
    case tracks(period: String, at: String?, level: Int)

    init(period: TrackPeriod, level: Int) {
        let query = period.query
        self = .tracks(period: query.period, at: query.at, level: level)
    }

    /// Only dates, digits and fixed words, so the name is always a safe file name.
    var fileName: String {
        switch self {
        case let .days(from, to): "days-\(from)-\(to).json"
        case let .day(day): "day-\(day).json"
        case let .tracks(period, at, level): "tracks-\(period)\(at.map { "-\($0)" } ?? "")-L\(level).json"
        }
    }

    /// Whether a confirmed deletion can have changed this query's reply. An area may touch any day.
    func isAffected(by target: DeletionTarget) -> Bool {
        guard case let .day(deleted) = target else { return true }
        switch self {
        case let .days(from, to): return from <= deleted && deleted <= to
        case let .day(day): return day == deleted
        case let .tracks(_, at, _): return at.map { deleted.description.hasPrefix($0) } ?? true
        }
    }
}

/// One hub page as received: the cursor it was requested with, its `ETag`, when the request was
/// sent, its items (tombstones already applied) and the cursor of the next page.
struct PageRecord<Item: Codable & Sendable>: Codable, Sendable {
    var cursor: String?
    var etag: String?
    var requestedAt: Date
    var items: [Item]
    var next: String?
}

/// A whole query: every cursor page in order.
struct CacheEntry<Item: Codable & Sendable>: Codable, Sendable {
    var key: CacheKey
    /// When the hub last answered every page.
    var fetchedAt: Date
    var pages: [PageRecord<Item>]

    var items: [Item] { pages.flatMap(\.items) }
}

/// A JSON file per query under one directory. A missing or unreadable file is a cache miss; a
/// failed write leaves the previous file, so the cache never fails a read that the hub answered.
struct HistoryDiskCache: Sendable {
    let directory: URL

    init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Points are kept in their cache form, with the scrub's cut flags (APP-01).
    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.userInfo[Point.cacheFormKey] = true
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.userInfo[Point.cacheFormKey] = true
        return decoder
    }

    func load<Item>(_ key: CacheKey, as _: Item.Type = Item.self) -> CacheEntry<Item>? {
        guard let data = try? Data(contentsOf: url(key)),
              let entry = try? Self.decoder.decode(CacheEntry<Item>.self, from: data),
              entry.key == key
        else { return nil }
        return entry
    }

    @discardableResult
    func save<Item>(_ entry: CacheEntry<Item>) -> Bool {
        guard let data = try? Self.encoder.encode(entry) else { return false }
        return (try? data.write(to: url(entry.key), options: .atomic)) != nil
    }

    /// Every cached query key.
    func keys() -> [CacheKey] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap { name in
            guard name.hasSuffix(".json"),
                  let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
                  let probe = try? JSONDecoder().decode(KeyProbe.self, from: data)
            else { return nil }
            return probe.key
        }
    }

    /// Clears every page's `ETag`, so the next read refetches each page whole; the items stay as the
    /// offline fallback until then.
    func forgetTags<Item: Codable & Sendable>(_ key: CacheKey, as type: Item.Type) {
        guard var entry = load(key, as: type) else { return }
        for index in entry.pages.indices { entry.pages[index].etag = nil }
        save(entry)
    }

    private func url(_ key: CacheKey) -> URL { directory.appendingPathComponent(key.fileName) }

    private struct KeyProbe: Decodable { var key: CacheKey }
}

/// Orders overlapping saves for each query. The history actor owns this state.
struct HistoryCacheReadOrder {
    private var nextRead = 0
    private var reads: [CacheKey: (active: Int, saved: Int)] = [:]

    mutating func begin(_ key: CacheKey) -> Int {
        nextRead += 1
        reads[key, default: (0, 0)].active += 1
        return nextRead
    }

    mutating func finish(_ key: CacheKey) {
        reads[key]?.active -= 1
        if reads[key]?.active == 0 { reads.removeValue(forKey: key) }
    }

    mutating func save<Item>(
        _ entry: CacheEntry<Item>, origin: HistoryOrigin, sequence: Int, cache: HistoryDiskCache, keep: Bool = true,
        scrub: ([PageRecord<Item>]) -> [PageRecord<Item>]
    ) -> CacheEntry<Item> {
        let key = entry.key
        // A fallback uses the saved reply at completion, which may have changed during the request.
        var entry = origin == .cache ? cache.load(key) ?? entry : entry
        entry.pages = scrub(entry.pages)
        if keep, origin == .cache || sequence > (reads[key]?.saved ?? 0) {
            let saved = cache.save(entry)
            if origin == .hub && saved { reads[key]?.saved = sequence }
        }
        return entry
    }
}

// MARK: Codable forms of the frozen reply types

struct DaySummaryRecord: Codable, Sendable, Hashable {
    var date: LocalDay
    var distanceMetres: Double
    var durationSeconds: Int
    var maxSpeed: Double?
    var pointCount: Int

    init(_ s: DaySummary) {
        date = s.date
        distanceMetres = s.distanceMetres
        durationSeconds = s.durationSeconds
        maxSpeed = s.maxSpeed
        pointCount = s.pointCount
    }

    var value: DaySummary {
        DaySummary(
            date: date, distanceMetres: distanceMetres, durationSeconds: durationSeconds, maxSpeed: maxSpeed,
            pointCount: pointCount)
    }
}

struct TrackLineRecord: Codable, Sendable, Hashable {
    var coordinates: [Coordinate]
    var source: PointSource
    var meanSpeed: Double?
    var visits: Int
    /// Circles a scrub cut the line at (APP-06); absent in what the hub sent and in older caches.
    var cutAt: [ZoneCircle]?

    init(_ l: TrackLine) {
        coordinates = l.coordinates
        source = l.source
        meanSpeed = l.meanSpeed
        visits = l.visits
        cutAt = l.cutAt.isEmpty ? nil : l.cutAt
    }

    var value: TrackLine {
        TrackLine(coordinates: coordinates, source: source, meanSpeed: meanSpeed, visits: visits, cutAt: cutAt ?? [])
    }
}

struct DayTrackRecord: Codable, Sendable, Hashable {
    var date: LocalDay
    var lines: [TrackLineRecord]

    init(_ t: DayTrack) {
        date = t.date
        lines = t.lines.map(TrackLineRecord.init)
    }

    var value: DayTrack { DayTrack(date: date, lines: lines.map(\.value)) }
}
