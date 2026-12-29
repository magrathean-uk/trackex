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

        // Phase 2: tiles held back. Before M1 the coarsest whole history was drawn locally; above the local budget
        // only today and the pending points are now (the routes come back with the tiles). Fresh tiles, model and
        // camera: nothing of phase 1 is carried over.
        driver.stop()
        let heldTiles = SyntheticTiles(world: world)
        heldTiles.allowed.withLock { $0 = false }
        let heldModel = MapModel(history: history, zones: nil, tiles: heldTiles)
        let heldSim = MapSim(
            driver: MapOverlayDriver(model: heldModel, renderer: GlowRenderCore()), model: heldModel, centre: world.home)
        #expect(heldSim.startCentre.x == sim.startCentre.x && heldSim.startCentre.y == sim.startCentre.y)
        MapPerf.startRecording()
        started = Date()
        await heldModel.load()
        await heldSim.refreshAndSettle()
        try await heldSim.script(pending: { await heldTiles.addPending(world); await heldModel.refreshAfterImport() })
        await heldModel.reload()
        await heldSim.refreshAndSettle()
        report["local"] = phaseRow(MapPerf.stopRecording(), wall: Date().timeIntervalSince(started), sim: heldSim)
        #expect(!heldModel.drawsFromTiles)
        #expect(heldModel.routesHeldForTiles)
        #expect(heldSim.loadedKeys() == 0)
        for source in [tiles, heldTiles] {
            let pending = await source.refresh().pending.flatMap(\.lines)
            #expect(pending.count == 3)
            #expect(Set(pending.map { $0.coordinates.map(\.latitude) }).count == pending.count)
        }

        try await sweep(world: world, history: history, into: &report)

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

    /// M5 sweep: the tile phase again on fresh tiles for each most-segments-per-path value
    /// (TRACKEX_MAP_SMOOTH_BATCHES, e.g. "8,64,512,0"; 0 is one path per stroke).
    private func sweep(world: SyntheticWorld, history: SyntheticHistory, into report: inout [String: Any]) async throws {
        let batches = (ProcessInfo.processInfo.environment["TRACKEX_MAP_SMOOTH_BATCHES"] ?? "")
            .split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        for batch in batches {
            RouteTileGeometry.segmentsPerPath.store(batch == 0 ? Int.max : batch, ordering: .relaxed)
            defer { RouteTileGeometry.segmentsPerPath.store(RouteTileGeometry.defaultSegmentsPerPath, ordering: .relaxed) }
            let tiles = SyntheticTiles(world: world)
            let model = MapModel(history: history, zones: nil, tiles: tiles)
            let sim = MapSim(driver: MapOverlayDriver(model: model, renderer: GlowRenderCore()), model: model, centre: world.home)
            MapPerf.startRecording()
            let started = Date()
            await model.load()
            await sim.refreshAndSettle()
            try await sim.script(pending: { await tiles.addPending(world); await model.refreshAfterImport() })
            report["tiles_batch_\(batch)"] = phaseRow(MapPerf.stopRecording(), wall: Date().timeIntervalSince(started), sim: sim)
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
            "blank_tile_draws": sim.blankTileDraws, "wall_s": (wall * 100).rounded() / 100,
            "strokes": MapPerf.strokeCount
        ]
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
    /// Where the camera started, and the source's key count when the counts were last reset.
    let startCentre: MKMapPoint
    private var loadedBefore = 0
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
        let start = MKMapPoint(CLLocationCoordinate2D(latitude: centre.latitude, longitude: centre.longitude))
        self.centre = start
        startCentre = start
        let tileSink = tileInvalidations, glowSink = glowInvalidations
        driver.tileRenderer?.invalidationHook.withLock { $0 = { rect in tileSink.rects.withLock { $0.append(rect) } } }
        driver.glowRenderer.invalidationHook.withLock { $0 = { rect in glowSink.rects.withLock { $0.append(rect) } } }
        resetCounts()
    }

    func resetCounts() {
        blankTileDraws = 0
        loadedBefore = (model.routeTiles as? SyntheticTiles)?.loadedCount ?? 0
    }

    /// Keys loaded since the counts were last reset.
    func loadedKeys() -> Int { ((model.routeTiles as? SyntheticTiles)?.loadedCount ?? 0) - loadedBefore }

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
                if model.drawsFromTiles, BenchInk.isBlank(ctx), let tiles = model.routeTiles as? SyntheticTiles {
                    let zoom = RouteTileGeometry.dataZoom(for: MKZoomScale(scale))
                    if RouteTileGeometry.keys(in: rect, zoom: zoom).contains(where: tiles.hasInk) { blankTileDraws += 1 }
                }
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
        driver.cameraMoved(zoomScale: MKZoomScale(zoomScale))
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
