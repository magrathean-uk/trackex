import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import Synchronization
import TrackexCore
@testable import TrackexHubClient

/// What one benchmark process measures, from the environment. The whole suite is off unless
/// TRACKEX_V11_DIR is set, so the default swift test run skips it.
struct BenchSettings {
    let directory: URL
    /// The folder of the hub dump: the size, with `-wide` after it for the wide variety history.
    let folder: String
    let level: Int

    var size: Int { Int(folder.prefix { $0.isNumber }) ?? 0 }
    var isWide: Bool { folder.hasSuffix("-wide") }

    var results: URL { directory.appendingPathComponent("phone-results.jsonl") }

    init?(_ env: [String: String]) {
        guard let dir = env["TRACKEX_V11_DIR"], let folder = env["TRACKEX_V11_SIZE"],
              let level = env["TRACKEX_V11_LEVEL"].flatMap(Int.init), (0...3).contains(level)
        else { return nil }
        self.directory = URL(fileURLWithPath: dir)
        self.folder = folder
        self.level = level
    }

    /// A dump that cannot be read whole or does not chain: a page missing, stale, of another query, or a last page
    /// that still names a next one.
    struct IncompleteDump: Error, CustomStringConvertible {
        let description: String
    }

    /// The reply pages the hub benchmark dumped for this size and level, in order, after `readPages` has checked
    /// them. A shorter or mixed history must never be reported as the benchmark row for the full one.
    /// A caller that decodes the pages itself should use `readPages`, which reads each page once.
    func pageURLs() throws -> [URL] {
        try readPages { try HubWire.tracksPage($0) }
    }

    /// Reads each page once, decodes it with `decode` and checks what was decoded: period `all`, this level, days
    /// ascending and after the previous cursor, a cursor issued by the hub for this query at or after the page's
    /// last day, and no cursor on the final page only. Returns the page files in order.
    @discardableResult
    func readPages(_ decode: (Data) throws -> TracksPage) throws -> [URL] {
        let urls = try numberedPageURLs()
        var position: LocalDay?
        for (index, url) in urls.enumerated() {
            try autoreleasepool {
                let page = try decode(Data(contentsOf: url))
                position = try check(page, index: index, isLast: index == urls.count - 1, after: position)
            }
        }
        return urls
    }

    private func numberedPageURLs() throws -> [URL] {
        let dump = directory.appendingPathComponent(folder)
        func url(_ index: Int) -> URL { dump.appendingPathComponent("tracks-L\(level)-p\(index).json") }
        var urls: [URL] = []
        while FileManager.default.fileExists(atPath: url(urls.count).path) { urls.append(url(urls.count)) }
        let prefix = "tracks-L\(level)-p"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dump.path)) ?? []
        let highest = names.compactMap { name -> Int? in
            guard name.hasPrefix(prefix), name.hasSuffix(".json") else { return nil }
            return Int(name.dropFirst(prefix.count).dropLast(".json".count))
        }.max()
        if let highest, highest >= urls.count {
            throw IncompleteDump(description: "page \(urls.count) is missing, but page \(highest) exists in \(dump.lastPathComponent)")
        }
        return urls
    }

    /// Checks one decoded page and returns the day its cursor stands at (nil on the final page).
    private func check(_ page: TracksPage, index: Int, isLast: Bool, after previous: LocalDay?) throws -> LocalDay? {
        func fail(_ problem: String) -> IncompleteDump { IncompleteDump(description: "page \(index) \(problem)") }
        guard page.period == .all, page.level == level else { throw fail("is not of period all at level \(level)") }
        let dates = page.days.map(\.date)
        guard zip(dates, dates.dropFirst()).allSatisfy({ $0 < $1 }) else { throw fail("has days out of order") }
        if index > 0 {
            guard let first = dates.first, let previous, first > previous else {
                throw fail("does not start after the previous cursor")
            }
        }
        guard let cursor = page.cursor else {
            if isLast { return nil }
            throw fail("is final, but later pages exist: they are stale")
        }
        if isLast { throw fail("still names a next page: the tail is missing") }
        guard let position = cursorPosition(cursor) else { throw fail("has a cursor of another query or a malformed one") }
        guard let last = dates.last, position >= last else { throw fail("has a cursor before its last day") }
        return position
    }

    /// The day in a hub cursor, `<hex day>.<tag>`, when the tag binds it to all-time tracks at this level
    /// (hub/src/api/history.rs, `cursor_for`).
    private func cursorPosition(_ cursor: String) -> LocalDay? {
        let parts = cursor.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count.isMultiple(of: 2) else { return nil }
        let digits = Array(parts[0])
        let bytes = stride(from: 0, to: digits.count, by: 2).compactMap { UInt8(String(digits[$0...($0 + 1)]), radix: 16) }
        guard bytes.count * 2 == digits.count, let text = String(bytes: bytes, encoding: .utf8) else { return nil }
        let tag = SHA256.hash(data: Data("tracks|all||\(level)\n\(text)".utf8)).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
        return tag == parts[1] ? LocalDay(text) : nil
    }

    /// Zones and deleted areas the benchmark world holds, which the map clips out.
    func clipCircles() throws -> [ZoneCircle] {
        let data = try Data(contentsOf: directory.appendingPathComponent(folder).appendingPathComponent("meta.json"))
        guard let meta = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
        return ["zones", "deleted"].flatMap { key in
            (meta[key] as? [[String: Double]] ?? []).compactMap { entry in
                guard let lat = entry["lat"], let lon = entry["lon"], let radius = entry["radius_m"] else { return nil }
                return ZoneCircle(centre: Coordinate(latitude: lat, longitude: lon), radiusMetres: radius)
            }
        }
    }
}

/// Physical footprint of this process in bytes (what the system counts against an app).
func footprintBytes() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
}

func mebibytes(_ bytes: UInt64) -> Double { Double(bytes) / 1_048_576 }

/// Samples the footprint every 10 ms on its own thread and keeps the peak since the last reset.
final class PeakSampler: Sendable {
    private struct State {
        var peak: UInt64 = 0
        var stopped = false
    }

    private let state = Mutex(State())
    private let finished = DispatchSemaphore(value: 0)
    private let read: @Sendable () -> UInt64

    init(read: @escaping @Sendable () -> UInt64 = { footprintBytes() }) {
        self.read = read
        let first = read()
        state.withLock { $0.peak = first }
        Thread.detachNewThread { [self] in
            while !state.withLock({ $0.stopped }) {
                sample()
                Thread.sleep(forTimeInterval: 0.01)
            }
            finished.signal()
        }
    }

    /// Takes one sample now, beside those of the thread.
    func sample() {
        let now = read()
        state.withLock { $0.peak = max($0.peak, now) }
    }

    /// The highest footprint seen since the previous call, restarting from the current one.
    func takePeak() -> UInt64 {
        let now = read()
        return state.withLock { state in
            let peak = max(state.peak, now)
            state.peak = now
            return peak
        }
    }

    func stop() {
        state.withLock { $0.stopped = true }
        finished.wait()
    }
}

/// The footprint at the start, and the growth above it: held now and the sampled peak. A footprint below the
/// start counts as no growth.
struct FootprintMeter: Sendable {
    let sampler: PeakSampler
    let baseline: UInt64
    private let read: @Sendable () -> UInt64

    init(read: @escaping @Sendable () -> UInt64 = { footprintBytes() }) {
        self.read = read
        baseline = read()
        sampler = PeakSampler(read: read)
    }

    func heldMiB() -> Double { above(read()) }

    /// Highest sampled footprint since the start or the previous call, above the start.
    func peakMiB() -> Double { above(sampler.takePeak()) }

    private func above(_ bytes: UInt64) -> Double { mebibytes(max(bytes, baseline) - baseline) }
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

/// Web-mercator projection onto a pixel viewport: the draw input the map hands the renderer.
struct BenchProjection: GlowProjection {
    let originX: Double
    let originY: Double
    let scale: Double

    /// Position on the unit square of the mercator world.
    static func unit(_ coordinate: Coordinate) -> (x: Double, y: Double) {
        let latitude = min(max(coordinate.latitude, -85), 85) * .pi / 180
        return ((coordinate.longitude + 180) / 360, (1 - log(tan(.pi / 4 + latitude / 2)) / .pi) / 2)
    }

    /// The whole `extent` fitted into a viewport of `width` by `height` pixels.
    init(fitting extent: BenchExtent, width: Double, height: Double) {
        let spanX = max(extent.maxX - extent.minX, 1e-9)
        let spanY = max(extent.maxY - extent.minY, 1e-9)
        scale = min(width / spanX, height / spanY)
        originX = (extent.minX + extent.maxX) / 2 - width / scale / 2
        originY = (extent.minY + extent.maxY) / 2 - height / scale / 2
    }

    /// A viewport `widthMetres` wide centred on `centre`.
    init(centre: Coordinate, widthMetres: Double, width: Double, height: Double) {
        let middle = Self.unit(centre)
        let unitWidth = widthMetres / (2 * .pi * Contract.earthRadiusMetres * cos(centre.latitude * .pi / 180))
        scale = width / unitWidth
        originX = middle.x - width / scale / 2
        originY = middle.y - height / scale / 2
    }

    func point(for coordinate: Coordinate) -> CGPoint {
        let unit = Self.unit(coordinate)
        return CGPoint(x: (unit.x - originX) * scale, y: (unit.y - originY) * scale)
    }

    func unitsPerMetre(at coordinate: Coordinate) -> CGFloat {
        CGFloat(scale / (2 * .pi * Contract.earthRadiusMetres * cos(coordinate.latitude * .pi / 180)))
    }
}

/// Bounds of every vertex on the mercator unit square, and their mean position.
struct BenchExtent {
    var minX = Double.infinity
    var maxX = -Double.infinity
    var minY = Double.infinity
    var maxY = -Double.infinity
    var vertices = 0
    var lines = 0
    private var sumLatitude = 0.0
    private var sumLongitude = 0.0

    var centre: Coordinate {
        Coordinate(latitude: sumLatitude / Double(max(vertices, 1)), longitude: sumLongitude / Double(max(vertices, 1)))
    }

    init(_ days: [DayTrack]) {
        for track in days {
            for line in track.lines {
                lines += 1
                for coordinate in line.coordinates {
                    let unit = BenchProjection.unit(coordinate)
                    minX = min(minX, unit.x)
                    maxX = max(maxX, unit.x)
                    minY = min(minY, unit.y)
                    maxY = max(maxY, unit.y)
                    sumLatitude += coordinate.latitude
                    sumLongitude += coordinate.longitude
                }
                vertices += line.coordinates.count
            }
        }
    }
}

/// `HistoryReading` that answers every tracks read with one fixed set, as a hub with this history would.
struct BenchHistory: HistoryReading {
    let set: TrackSet
    let circles: [ZoneCircle]

    func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        HistoryValue(value: [], origin: .hub, fetchedAt: Date())
    }

    func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> { throw CancellationError() }

    func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        HistoryValue(value: set, origin: .hub, fetchedAt: Date())
    }

    func clipCircles() async throws -> [ZoneCircle] { circles }

    func invalidate(after target: DeletionTarget) async {}
}
