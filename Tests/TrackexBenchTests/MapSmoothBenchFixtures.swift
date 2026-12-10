#if os(macOS)
import Foundation
import Synchronization
import TrackexCore
@testable import TrackexUI

// MARK: Synthetic history

/// A deterministic history of about `points` points around an open-ocean origin: a daily commute with GPS
/// noise and an outing every third day, 1,000 days. No real coordinates.
struct SyntheticWorld: Sendable {
    struct Line: Sendable {
        var day: Int
        var coordinates: [Coordinate]
        var speed: Double
    }

    static let origin = Coordinate(latitude: -40, longitude: -20)
    let days: [LocalDay]
    let lines: [Line]
    let home: Coordinate
    var pointCount: Int { lines.reduce(0) { $0 + $1.coordinates.count } }
    var coarsestVertexCount: Int { coarsest().reduce(0) { $0 + $1.lines.reduce(0) { $0 + $1.coordinates.count } } }

    init(points: Int) {
        var rng = SplitMix(seed: 0x7EAC_E5)
        let dayCount = 1_000
        let today = MapTileMode.today() ?? LocalDay(year: 2026, month: 12, day: 9)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let todayDate = calendar.date(from: DateComponents(year: today.year, month: today.month, day: today.day))!
        days = (0..<dayCount).map { offset in
            let date = calendar.date(byAdding: .day, value: offset - dayCount, to: todayDate)!
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            return LocalDay(year: parts.year!, month: parts.month!, day: parts.day!)!
        }
        func at(_ east: Double, _ north: Double) -> Coordinate {
            let lat = Self.origin.latitude + north / 111_195
            return Coordinate(latitude: lat, longitude: Self.origin.longitude + east / (111_195 * cos(lat * .pi / 180)))
        }
        home = at(0, 0)
        // The commute: a fixed wobbly route 6 km east and 2 km north.
        let perDay = points / dayCount
        var built: [Line] = []
        for day in 0..<dayCount {
            let outing = day % 3 == 0
            let commutePoints = outing ? perDay / 2 : perDay
            let half = commutePoints / 2
            for leg in 0..<2 {
                var coordinates: [Coordinate] = []
                coordinates.reserveCapacity(half)
                for i in 0..<half {
                    let t = Double(leg == 0 ? i : half - 1 - i) / Double(half - 1)
                    let east = t * 6_000 + sin(t * 9) * 300 + rng.noise(5)
                    let north = t * 2_000 + cos(t * 7) * 200 + rng.noise(5)
                    coordinates.append(at(east, north))
                }
                built.append(Line(day: day, coordinates: coordinates, speed: 12))
            }
            if outing {
                let count = perDay - commutePoints
                let bearing = rng.unit() * 2 * .pi
                let reach = 5_000 + rng.unit() * 25_000
                var coordinates: [Coordinate] = []
                for i in 0..<count {
                    let t = Double(i) / Double(count - 1)
                    let east = cos(bearing) * reach * t + sin(t * 13 + Double(day)) * 400 + rng.noise(5)
                    let north = sin(bearing) * reach * t + cos(t * 11 + Double(day)) * 400 + rng.noise(5)
                    coordinates.append(at(east, north))
                }
                built.append(Line(day: day, coordinates: coordinates, speed: day % 2 == 0 ? 1.4 : 20))
            }
        }
        lines = built
    }

    /// The coarsest level: every 14th point (level 3 keeps about one vertex in 14 points).
    func coarsest() -> [DayTrack] {
        var byDay: [Int: [TrackLine]] = [:]
        for line in lines {
            var kept = stride(from: 0, to: line.coordinates.count, by: 14).map { line.coordinates[$0] }
            if let last = line.coordinates.last, kept.last != last { kept.append(last) }
            byDay[line.day, default: []].append(
                TrackLine(coordinates: kept, source: .phone, meanSpeed: line.speed, visits: 1))
        }
        return byDay.keys.sorted().map { DayTrack(date: days[$0], lines: byDay[$0]!) }
    }

    var summary: RouteTileSummary {
        RouteTileSummary(
            revision: "bench", days: days, vertices: coarsestVertexCount,
            bounds: .init(west: -20.5, south: -40.4, east: -19.5, north: -39.6), points: pointCount)
    }
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func noise(_ metres: Double) -> Double { (unit() * 2 - 1) * metres }
}

actor SyntheticHistory: HistoryReading {
    let world: SyntheticWorld
    private let coarse: [DayTrack]
    init(world: SyntheticWorld) {
        self.world = world
        coarse = world.coarsest()
    }

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        HistoryValue(value: [], origin: .hub, fetchedAt: Date())
    }
    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> { throw CocoaError(.fileNoSuchFile) }
    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        var days = coarse
        if case let .day(day) = period { days = days.filter { $0.date == day } }
        return HistoryValue(value: TrackSet(period: period, level: level, days: days), origin: .hub, fetchedAt: Date())
    }
    func clipCircles() async throws -> [ZoneCircle] {
        [ZoneCircle(centre: world.home, radiusMetres: 150)]
    }
    func invalidate(after target: DeletionTarget) async {}
}

/// Hub route tiles built on demand from the synthetic history, as the hub builds them: endpoints snapped to
/// tile pixels, repeats merged into one segment with a weight, at most the segment budget kept (heaviest).
final class SyntheticTiles: RouteTileProviding, Sendable {
    private struct Segment: Sendable {
        var x1, y1, x2, y2: Double
        var day: UInt16
        var bin: UInt8
    }
    private static let baseZoom: Int32 = 16
    private static let bucketZoom: Int32 = 10
    private let buckets: [Int64: [Segment]]
    private let days: [LocalDay]
    private let cache = Mutex<[RouteTileKey: RouteTile]>([:])
    private let loaded = Mutex(0)
    let allowed = Mutex(true)
    private let pending = Mutex<[DayTrack]>([])
    private let summary: RouteTileSummary

    convenience init(world: SyntheticWorld) {
        self.init(lines: world.lines, days: world.days, summary: world.summary)
    }

    /// Tiles of any lines (the sample city for the pictures), `days` oldest first.
    init(lines: [SyntheticWorld.Line], days worldDays: [LocalDay], summary: RouteTileSummary) {
        days = worldDays.reversed()
        self.summary = summary
        let worldPixels = Double(Int64(1) << Self.baseZoom) * RouteTilePayload.tilePixels
        func pixel(_ c: Coordinate) -> (Double, Double) {
            let radians = c.latitude * .pi / 180
            return ((c.longitude + 180) / 360 * worldPixels, (1 - log(tan(radians) + 1 / cos(radians)) / .pi) / 2 * worldPixels)
        }
        let bucketSpan = RouteTilePayload.tilePixels * Double(Int64(1) << (Self.baseZoom - Self.bucketZoom))
        var buckets: [Int64: [Segment]] = [:]
        let dayCount = worldDays.count
        for line in lines {
            let bin = UInt8(RouteTilePayload.speedBin(metresPerSecond: line.speed) ?? 255)
            let day = UInt16(dayCount - 1 - line.day)
            var previous = pixel(line.coordinates[0])
            for coordinate in line.coordinates.dropFirst() {
                let next = pixel(coordinate)
                let bucket = Int64((previous.0 + next.0) / 2 / bucketSpan) << 32 | Int64((previous.1 + next.1) / 2 / bucketSpan)
                buckets[bucket, default: []].append(Segment(x1: previous.0, y1: previous.1, x2: next.0, y2: next.1, day: day, bin: bin))
                previous = next
            }
        }
        self.buckets = buckets
    }

    func addPending(_ world: SyntheticWorld) async {
        pending.withLock { tracks in
            let n = Double(tracks.count)
            let a = Coordinate(latitude: world.home.latitude + 0.002 * n, longitude: world.home.longitude + 0.003)
            let b = Coordinate(latitude: a.latitude + 0.001, longitude: a.longitude + 0.001)
            let today = MapTileMode.today() ?? world.days.last!
            tracks = [DayTrack(date: today, lines: (tracks.first?.lines ?? [])
                + [TrackLine(coordinates: [a, b], source: .phone, meanSpeed: 1.4, visits: 1)])]
        }
    }

    var loadedCount: Int { loaded.withLock { $0 } }

    private let ink = Mutex<[RouteTileKey: Bool]>([:])

    /// Whether the tile at `key` holds any segment once built (memoised apart from the cache): a blank draw
    /// counts as a flash only where routes are.
    func hasInk(_ key: RouteTileKey) -> Bool {
        if let known = ink.withLock({ $0[key] }) { return known }
        let value = build(key).segmentCount > 0
        ink.withLock { $0[key] = value }
        return value
    }

    func cachedTile(_ key: RouteTileKey) -> RouteTile? { cache.withLock { $0[key] } }

    func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] {
        let changed = Mutex<[RouteTileKey]>([])
        await load(keys) { keys in changed.withLock { $0 += keys } }
        return changed.withLock { $0 }
    }

    func load(_ keys: [RouteTileKey], onChange: @escaping @Sendable ([RouteTileKey]) -> Void) async {
        for key in keys where cachedTile(key) == nil {
            // A disk or hub round trip.
            try? await Task.sleep(for: .milliseconds(2))
            let tile = build(key)
            cache.withLock { $0[key] = tile }
            loaded.withLock { $0 += 1 }
            onChange([key])
        }
    }

    func refresh() async -> RouteTileRefresh {
        RouteTileRefresh(
            tilesAllowed: allowed.withLock { $0 }, pending: pending.withLock { $0 }, hasCache: true, summary: summary)
    }

    func checkDeletions() async -> Bool { allowed.withLock { $0 } }
    func trimMemory() {}

    private func build(_ key: RouteTileKey) -> RouteTile {
        let scale = Double(Int64(1) << (Self.baseZoom - key.z))
        let span = RouteTilePayload.tilePixels * scale
        let minX = Double(key.x) * span, minY = Double(key.y) * span
        let pad = 2 * scale
        let shift = Self.baseZoom - Self.bucketZoom
        let bucketSpan = RouteTilePayload.tilePixels * Double(Int64(1) << shift)
        let bx0 = Int64(((minX - pad) / bucketSpan).rounded(.down)) - 1, bx1 = Int64(((minX + span + pad) / bucketSpan).rounded(.down)) + 1
        let by0 = Int64(((minY - pad) / bucketSpan).rounded(.down)) - 1, by1 = Int64(((minY + span + pad) / bucketSpan).rounded(.down)) + 1
        struct Snap: Hashable { var x1, y1, x2, y2: Int16 }
        struct Merged { var weight: Int, day: UInt16, bin: UInt8 }
        var merged: [Snap: Merged] = [:]
        for bx in bx0...bx1 {
            for by in by0...by1 {
                for s in buckets[bx << 32 | by] ?? [] {
                    if max(s.x1, s.x2) < minX - pad || min(s.x1, s.x2) > minX + span + pad
                        || max(s.y1, s.y2) < minY - pad || min(s.y1, s.y2) > minY + span + pad { continue }
                    let snap = Snap(
                        x1: Int16(((s.x1 - minX) / scale).rounded()), y1: Int16(((s.y1 - minY) / scale).rounded()),
                        x2: Int16(((s.x2 - minX) / scale).rounded()), y2: Int16(((s.y2 - minY) / scale).rounded()))
                    if snap.x1 == snap.x2 && snap.y1 == snap.y2 { continue }
                    let previous = merged[snap]
                    merged[snap] = Merged(weight: (previous?.weight ?? 0) + 1, day: min(previous?.day ?? .max, s.day), bin: s.bin)
                }
            }
        }
        let kept = merged.sorted { $0.value.weight > $1.value.weight }.prefix(RouteTilePayload.segmentBudget)
        var data = Data(capacity: kept.count * 12)
        for (snap, value) in kept {
            for v in [snap.x1, snap.y1, snap.x2, snap.y2] { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
            withUnsafeBytes(of: value.day.littleEndian) { data.append(contentsOf: $0) }
            data.append(contentsOf: [value.bin, UInt8(min(value.weight, 255))])
        }
        return RouteTile(key: key, segments: data, days: days, stride: 12)
    }
}
#endif
