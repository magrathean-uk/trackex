#if os(macOS)
import CoreGraphics
import Foundation
import MapKit
import Synchronization
import Testing
import TrackexCore
@testable import TrackexUI

/// Map smoothness bench (M10): replays one pan and zoom script over a synthetic 1M-point history through
/// the production overlay path (`MapOverlayDriver`, both renderers, `MapModel`) and a stand-in for MapKit
/// that draws each visible 256-point map tile that is new or was invalidated, then waits for loads to settle
/// and draws again what they invalidated. It reports draw counts, draw time, main-actor preparation time and
/// invalidations from `MapPerf`. Phase "tiles" draws from synthetic hub tiles (a 1M history is tile mode);
/// phase "local" is the same history with tiles held back (an unconfirmed deletion), drawn from the coarsest
/// level. Off unless TRACKEX_MAP_SMOOTH is set; TRACKEX_MAP_SMOOTH_OUT appends the JSON row to a file.
@Suite("Map smoothness bench", .enabled(if: ProcessInfo.processInfo.environment["TRACKEX_MAP_SMOOTH"] != nil))
@MainActor
struct MapSmoothBenchTests {
    @Test("Pan and zoom replay over a 1M-point history")
    func replay() async throws {
        let world = SyntheticWorld(points: 1_000_000)
        let tiles = SyntheticTiles(world: world)
        let history = SyntheticHistory(world: world)
        let model = MapModel(history: history, zones: nil, tiles: tiles)
        let driver = MapOverlayDriver(model: model, renderer: GlowRenderCore())
        let sim = MapSim(driver: driver, model: model, centre: world.home)
        var report: [String: Any] = ["points": world.pointCount, "coarsest_vertices": world.coarsestVertexCount]

        // Phase 1: tile mode.
        MapPerf.startRecording()
        var started = Date()
        await model.load()
        await sim.refreshAndSettle()
        try await sim.script(pending: { await tiles.addPending(world) ; await model.refreshAfterImport() })
        report["tiles"] = phaseRow(MapPerf.stopRecording(), wall: Date().timeIntervalSince(started), sim: sim)
        #expect(model.drawsFromTiles)

        // Phase 2: tiles held back; the coarsest whole history is drawn locally.
        sim.resetCounts()
        tiles.allowed.withLock { $0 = false }
        MapPerf.startRecording()
        started = Date()
        await model.reload()
        await sim.refreshAndSettle()
        try await sim.script(pending: { await tiles.addPending(world); await model.refreshAfterImport() })
        await model.reload()
        await sim.refreshAndSettle()
        report["local"] = phaseRow(MapPerf.stopRecording(), wall: Date().timeIntervalSince(started), sim: sim)
        #expect(!model.drawsFromTiles)

        let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        let line = String(bytes: data, encoding: .utf8) ?? ""
        print("MAP-SMOOTH \(line)")
        if let out = ProcessInfo.processInfo.environment["TRACKEX_MAP_SMOOTH_OUT"] {
            let url = URL(fileURLWithPath: out)
            if !FileManager.default.fileExists(atPath: out) { FileManager.default.createFile(atPath: out, contents: nil) }
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((line + "\n").utf8))
            try handle.close()
        }
    }

    private func phaseRow(
        _ result: (intervals: [MapPerf.Interval: MapPerf.Totals], invalidations: MapPerf.Invalidations),
        wall: Double, sim: MapSim
    ) -> [String: Any] {
        func ms(_ interval: MapPerf.Interval) -> Double { ((result.intervals[interval]?.seconds ?? 0) * 1_000).rounded() }
        func count(_ interval: MapPerf.Interval) -> Int { result.intervals[interval]?.count ?? 0 }
        return [
            "tile_draws": count(.tileDraw), "tile_draw_ms": ms(.tileDraw),
            "local_draws": count(.localDraw), "local_draw_ms": ms(.localDraw),
            "main_prep": count(.mainPrep), "main_prep_ms": ms(.mainPrep),
            "loads": count(.tileLoad), "tile_keys_loaded": sim.loadedKeys(),
            "invalidate_full": result.invalidations.full, "invalidate_rects": result.invalidations.rects,
            "blank_tile_draws": sim.blankTileDraws, "wall_s": (wall * 100).rounded() / 100
        ]
    }
}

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

    init(world: SyntheticWorld) {
        days = world.days.reversed()
        summary = world.summary
        let worldPixels = Double(Int64(1) << Self.baseZoom) * RouteTilePayload.tilePixels
        func pixel(_ c: Coordinate) -> (Double, Double) {
            let radians = c.latitude * .pi / 180
            return ((c.longitude + 180) / 360 * worldPixels, (1 - log(tan(radians) + 1 / cos(radians)) / .pi) / 2 * worldPixels)
        }
        let bucketSpan = RouteTilePayload.tilePixels * Double(Int64(1) << (Self.baseZoom - Self.bucketZoom))
        var buckets: [Int64: [Segment]] = [:]
        let dayCount = world.days.count
        for line in world.lines {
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
        var merged: [Snap: (weight: Int, day: UInt16, bin: UInt8)] = [:]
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
                    merged[snap] = ((previous?.weight ?? 0) + 1, min(previous?.day ?? .max, s.day), s.bin)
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

// MARK: MapKit stand-in

/// Draws each visible 256-point map tile of both overlays when it is new at the current zoom or was invalidated,
/// at two device pixels a point, and settles loads between camera steps.
@MainActor
final class MapSim {
    private struct TileID: Hashable { var z: Int, x: Int, y: Int }

    let driver: MapOverlayDriver
    let model: MapModel
    private var centre: MKMapPoint
    private var zoom = 13
    private let viewport = CGSize(width: 390, height: 844)
    private var renderedTiles = Set<TileID>()
    private var renderedGlow = Set<TileID>()
    final class Sink: Sendable {
        let rects = Mutex<[MKMapRect?]>([])
        func take() -> [MKMapRect?] { rects.withLock { list in defer { list = [] }; return list } }
    }
    private let tileInvalidations = Sink()
    private let glowInvalidations = Sink()
    private(set) var blankTileDraws = 0
    private var context: CGContext?

    init(driver: MapOverlayDriver, model: MapModel, centre: Coordinate) {
        self.driver = driver
        self.model = model
        self.centre = MKMapPoint(CLLocationCoordinate2D(latitude: centre.latitude, longitude: centre.longitude))
        let tileSink = tileInvalidations, glowSink = glowInvalidations
        driver.tileRenderer?.invalidationHook.withLock { $0 = { rect in tileSink.rects.withLock { $0.append(rect) } } }
        driver.glowRenderer.invalidationHook.withLock { $0 = { rect in glowSink.rects.withLock { $0.append(rect) } } }
    }

    func resetCounts() { blankTileDraws = 0 }

    func loadedKeys() -> Int { (model.routeTiles as? SyntheticTiles)?.loadedCount ?? 0 }

    private var zoomScale: Double { pow(2, Double(zoom - 20)) }

    private func visible() -> [TileID] {
        let width = viewport.width / zoomScale, height = viewport.height / zoomScale
        let span = 256 / zoomScale
        let x0 = Int(((centre.x - width / 2) / span).rounded(.down)), x1 = Int(((centre.x + width / 2) / span).rounded(.down))
        let y0 = Int(((centre.y - height / 2) / span).rounded(.down)), y1 = Int(((centre.y + height / 2) / span).rounded(.down))
        return (y0...y1).flatMap { y in (x0...x1).map { TileID(z: zoom, x: $0, y: y) } }
    }

    private func mapRect(_ id: TileID) -> MKMapRect {
        let span = 256 / pow(2, Double(id.z - 20))
        return MKMapRect(x: Double(id.x) * span, y: Double(id.y) * span, width: span, height: span)
    }

    private func apply(_ invalidations: Sink, to rendered: inout Set<TileID>) -> Bool {
        let rects = invalidations.take()
        guard !rects.isEmpty else { return false }
        for rect in rects {
            guard let rect else { rendered.removeAll(); continue }
            rendered = rendered.filter { !mapRect($0).intersects(rect) }
        }
        return true
    }

    /// Draws what is visible and not drawn; true when anything was drawn.
    private func drawDirty() -> Bool {
        var drew = false
        let scale = zoomScale
        for id in visible() {
            let rect = mapRect(id)
            if let tileRenderer = driver.tileRenderer, !renderedTiles.contains(id) {
                renderedTiles.insert(id)
                let ctx = freshContext(rect: rect, scale: scale)
                tileRenderer.draw(rect, zoomScale: MKZoomScale(scale), in: ctx)
                if model.drawsFromTiles, isBlank(ctx) { blankTileDraws += 1 }
                drew = true
            }
            if !renderedGlow.contains(id) {
                renderedGlow.insert(id)
                driver.glowRenderer.draw(rect, zoomScale: MKZoomScale(scale), in: freshContext(rect: rect, scale: scale))
                drew = true
            }
        }
        return drew
    }

    /// True when the drawn tile holds no ink at all (a blank where routes may be).
    private func isBlank(_ ctx: CGContext) -> Bool {
        guard let data = ctx.data else { return true }
        let bytes = data.bindMemory(to: UInt8.self, capacity: ctx.bytesPerRow * ctx.height)
        for row in stride(from: 0, to: ctx.height, by: 8) {
            for column in stride(from: 3, to: ctx.width * 4, by: 32) where bytes[row * ctx.bytesPerRow + column] != 0 {
                return false
            }
        }
        return true
    }

    private func freshContext(rect: MKMapRect, scale: Double) -> CGContext {
        let side = 512
        if context == nil {
            context = CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        }
        let ctx = context!
        ctx.resetClip()
        ctx.concatenate(ctx.ctm.inverted())
        ctx.clear(CGRect(x: 0, y: 0, width: side, height: side))
        ctx.scaleBy(x: CGFloat(scale * 2), y: CGFloat(scale * 2))
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        return ctx
    }

    /// Hands the model's content to the overlays, then draws and waits until loads and invalidations are quiet.
    func refreshAndSettle() async {
        driver.refresh(model, wantsBounds: false)
        await settle()
    }

    func settle() async {
        var quiet = 0
        for _ in 0..<2_000 where quiet < 20 {
            driver.refresh(model, wantsBounds: false)
            let a = apply(tileInvalidations, to: &renderedTiles)
            let b = apply(glowInvalidations, to: &renderedGlow)
            let drew = drawDirty()
            quiet = a || b || drew ? 0 : quiet + 1
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private func setZoom(_ next: Int) async {
        zoom = next
        renderedTiles.removeAll()
        renderedGlow.removeAll()
        let metresPerPoint = 1 / zoomScale / MKMapPointsPerMeterAtLatitude(centre.coordinate.latitude)
        await model.zoomChanged(metresPerPoint: metresPerPoint)
        await settle()
    }

    private func pan(points: Double) async {
        centre.x += points / zoomScale
        await settle()
    }

    /// The camera script: pans at city zoom with new pending points, zooms out three levels and in four,
    /// pans again, then taps five times along the commute.
    func script(pending: () async -> Void) async throws {
        await setZoom(13)
        for step in 0..<12 {
            await pan(points: 120)
            if step % 4 == 3 {
                await pending()
                await settle()
            }
        }
        for z in [12, 11, 10] { await setZoom(z) }
        for z in [11, 12, 13, 14] { await setZoom(z) }
        for _ in 0..<6 { await pan(points: -150) }
        for i in 0..<5 {
            let point = MKMapPoint(x: centre.x + Double(i) * 40 / zoomScale, y: centre.y)
            let tolerance = 22 / zoomScale / MKMapPointsPerMeterAtLatitude(point.coordinate.latitude)
            model.open(at: Coordinate(latitude: point.coordinate.latitude, longitude: point.coordinate.longitude),
                       toleranceMetres: tolerance)
            model.openedDay = nil
        }
    }
}
#endif
