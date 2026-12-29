import Foundation
import Synchronization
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

    /// The query a cache file holds, from its name alone; nil for any other file.
    init?(fileName: String) {
        guard fileName.hasSuffix(".json"), let key = Self.parsed(fileName.dropLast(5)), key.fileName == fileName else { return nil }
        self = key
    }

    private static func parsed(_ name: Substring) -> CacheKey? {
        if name.hasPrefix("days-") {
            guard let from = LocalDay(String(name.dropFirst(5).prefix(10))), let to = LocalDay(String(name.suffix(10))) else { return nil }
            return .days(from: from, to: to)
        }
        if name.hasPrefix("day-") { return LocalDay(String(name.dropFirst(4))).map(CacheKey.day) }
        guard name.hasPrefix("tracks-"), let mark = name.range(of: "-L", options: .backwards),
              let level = Int(name[mark.upperBound...]) else { return nil }
        let query = name[..<mark.lowerBound].dropFirst(7).split(separator: "-", maxSplits: 1).map(String.init)
        guard let period = query.first else { return nil }
        return .tracks(period: period, at: query.count > 1 ? query[1] : nil, level: level)
    }

    /// The one local day a query is about; nil for a longer one.
    var oneDay: LocalDay? {
        switch self {
        case let .day(day): day
        case let .tracks("day", at?, _): LocalDay(at)
        case .days, .tracks: nil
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

extension PageRecord: Equatable where Item: Equatable {}

/// A whole query: every cursor page in order.
struct CacheEntry<Item: Codable & Sendable>: Codable, Sendable {
    var key: CacheKey
    /// When the hub last answered every page.
    var fetchedAt: Date
    var pages: [PageRecord<Item>]

    var items: [Item] { pages.flatMap(\.items) }

    /// When the request of its oldest page was sent: a deletion confirmed before that is in every page.
    var readSince: Date { pages.map(\.requestedAt).min() ?? fetchedAt }
}

/// The file operations of both history caches, replaceable so a test can fail or interrupt each step.
struct CacheDisk: Sendable {
    var list: @Sendable (URL) throws -> [URL] = {
        try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)
    }
    var read: @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) }
    var write: @Sendable (Data, URL, Data.WritingOptions) throws -> Void = { try $0.write(to: $1, options: $2) }
    var remove: @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }

    /// Whether `error` says that there is no such file or folder.
    static func isMissing(_ error: any Error) -> Bool {
        let code = (error as? CocoaError)?.code
        return code == .fileNoSuchFile || code == .fileReadNoSuchFile
    }

    /// Gets rid of what `file` holds: removed, or emptied in place when it cannot be (a folder that refuses changes
    /// can still hold a writable file). False when the old content may still be there.
    func discard(_ file: URL) -> Bool {
        do {
            try remove(file)
            return true
        } catch {
            if Self.isMissing(error) { return true }
        }
        return (try? write(Data(), file, [])) != nil
    }
}

/// A JSON file per query under one directory. A missing or unreadable file is a cache miss; a
/// failed write leaves the previous file, so the cache never fails a read that the hub answered.
struct HistoryDiskCache: Sendable {
    let directory: URL
    /// The files about one day (points and track lines) kept: at most so many, of so many bytes in all. One is added
    /// for every day ever opened, unlike the few that hold the whole history, a year or a list.
    let oneDayFiles: Int
    let oneDayBytes: Int
    let disk: CacheDisk
    /// An unfinished `removeAll`, kept here too in case its marker file could not be written.
    let doubt = Doubt()

    final class Doubt: Sendable {
        let held = Mutex(false)
    }

    init(directory: URL, oneDayFiles: Int = 400, oneDayBytes: Int = 100 * 1_048_576, disk: CacheDisk = CacheDisk()) {
        self.directory = directory
        self.disk = disk
        self.oneDayFiles = oneDayFiles
        self.oneDayBytes = oneDayBytes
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

    /// Nil while a `removeAll` is unfinished: what is left is not trusted.
    func load<Item>(_ key: CacheKey, as _: Item.Type = Item.self) -> CacheEntry<Item>? {
        guard !isDoubtful else { return nil }
        return (try? disk.read(url(key))).flatMap { decode($0, as: key) }
    }

    func decode<Item>(_ data: Data, as key: CacheKey) -> CacheEntry<Item>? {
        guard let entry = try? Self.decoder.decode(CacheEntry<Item>.self, from: data), entry.key == key else { return nil }
        return entry
    }

    /// An unfinished `removeAll` is finished first, or nothing is saved: a fresh reply is never put among old ones.
    @discardableResult
    func save<Item>(_ entry: CacheEntry<Item>) -> Bool {
        guard !isDoubtful || removeAll(), write(entry) else { return false }
        if entry.key.oneDay != nil { trimOneDayFiles() }
        return true
    }

    func write<Item>(_ entry: CacheEntry<Item>) -> Bool {
        guard let data = try? Self.encoder.encode(entry) else { return false }
        return (try? disk.write(data, url(entry.key), .atomic)) != nil
    }

    /// Every cached query key, from the file names: no file is opened. Empty when the folder cannot be listed; a
    /// caller that must see every file uses `listedKeys`.
    func keys() -> [CacheKey] { (try? listedKeys()) ?? [] }

    /// As `keys`, but a folder that is there and cannot be listed is an error.
    func listedKeys() throws -> [CacheKey] {
        do {
            return try disk.list(directory).compactMap { CacheKey(fileName: $0.lastPathComponent) }
        } catch where CacheDisk.isMissing(error) {
            return []
        }
    }

    /// Clears every page's `ETag`, so the next read refetches each page whole; the items stay as the
    /// offline fallback until then. A file that keeps its tags because it cannot be written is discarded.
    func forgetTags<Item: Codable & Sendable>(_ key: CacheKey, as type: Item.Type) {
        guard var entry = load(key, as: type) else { return }
        for index in entry.pages.indices { entry.pages[index].etag = nil }
        if !write(entry), !disk.discard(url(key)) { removeAll() }
    }

    func url(_ key: CacheKey) -> URL { directory.appendingPathComponent(key.fileName) }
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

    mutating func save<Item: Equatable>(
        _ entry: CacheEntry<Item>, origin: HistoryOrigin, sequence: Int, cache: HistoryDiskCache, keep: Bool = true,
        scrub: ([PageRecord<Item>]) -> [PageRecord<Item>]
    ) -> CacheEntry<Item> {
        let key = entry.key
        // A fallback uses the saved reply at completion, which may have changed during the request.
        let onDisk: CacheEntry<Item>? = origin == .cache ? cache.load(key) : nil
        var entry = onDisk ?? entry
        entry.pages = scrub(entry.pages)
        // A reply about more than one day that is on disk as it stands is not written again. A one-day file is:
        // its modification date is its last use (`trimOneDayFiles`).
        let unchanged = key.oneDay == nil && onDisk.map { $0.pages == entry.pages } == true
        if keep, !unchanged, origin == .cache || sequence > (reads[key]?.saved ?? 0) {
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
