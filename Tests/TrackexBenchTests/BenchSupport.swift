import CoreGraphics
import Darwin
import Foundation
import Synchronization
import TrackexCore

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

    /// A dump that cannot be read whole: a page missing in the middle, or the last page still names a next one.
    struct IncompleteDump: Error, CustomStringConvertible {
        let description: String
    }

    /// The reply pages the hub benchmark dumped for this size and level, in order. A missing middle page, or a
    /// last page that still carries a cursor (its tail is missing), is an error: a shorter history must never be
    /// reported as the benchmark row for the full one.
    func pageURLs() throws -> [URL] {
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
        if let last = urls.last, try !Data(contentsOf: last).hasNoNextCursor {
            throw IncompleteDump(description: "the last page \(urls.count - 1) still names a next page: the tail is missing")
        }
        return urls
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

    init() {
        state.withLock { $0.peak = footprintBytes() }
        Thread.detachNewThread { [self] in
            while !state.withLock({ $0.stopped }) {
                let now = footprintBytes()
                state.withLock { $0.peak = max($0.peak, now) }
                Thread.sleep(forTimeInterval: 0.01)
            }
            finished.signal()
        }
    }

    /// The highest footprint seen since the previous call, restarting from the current one.
    func takePeak() -> UInt64 {
        let now = footprintBytes()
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

private extension Data {
    /// Whether the last `"cursor":` member of the reply is null, as the hub writes it on a final page.
    var hasNoNextCursor: Bool {
        let text = String(bytes: self, encoding: .utf8) ?? ""
        guard let key = text.range(of: "\"cursor\":", options: .backwards) else { return true }
        return text[key.upperBound...].hasPrefix("null")
    }
}
