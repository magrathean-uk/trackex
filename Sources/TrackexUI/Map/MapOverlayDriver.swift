#if os(iOS) || os(macOS)
import MapKit
import TrackexCore

/// The all-time map's two route overlays and what they show, apart from the map view so the bench can
/// drive it on macOS: the glow overlay strokes what the phone draws itself, the tile overlay draws hub
/// route tiles under it. `refresh` hands each renderer the model's content when it changed.
@MainActor
public final class MapOverlayDriver {
    public let glowOverlay = GlowOverlay()
    public let glowRenderer: GlowOverlayRenderer
    /// Hub route tiles under the glow lines, when the model has a tile source (`MapTiles.swift`).
    public let tileOverlay = RouteTileOverlay()
    public let tileRenderer: RouteTileOverlayRenderer?

    public init(model: MapModel, renderer: any GlowRendering) {
        glowRenderer = GlowOverlayRenderer(overlay: glowOverlay, renderer: renderer)
        if let tiles = model.routeTiles {
            tileRenderer = RouteTileOverlayRenderer(overlay: tileOverlay, tiles: tiles)
        } else {
            tileRenderer = nil
        }
    }

    /// What a content swap must match to repaint only the lines that changed (M2): anything else changing
    /// reshapes lines already drawn, so everything is drawn again.
    private struct Base: Equatable {
        var generation: Int
        var level: Int?
        var tiled: Bool
    }

    private var base: Base?
    /// What the glow renderer shows now.
    private var content = GlowOverlayContent.empty
    /// What the glow renderer shows now, for the "Show My Routes" rule (`MapRoutesReturn`).
    var currentContent: GlowOverlayContent { content }
    /// The revision last asked for; a preparation for an older one is dropped.
    private var requested = -1
    private var preparation: Task<Void, Never>?
    /// The detached build and comparison behind `preparation`, cancelled with it (APP-10).
    private(set) var preparationWork: Task<Prepared?, Never>?
    /// The bounds of every route, for the first fit: set with each content swap asked for with `wantsBounds`.
    public private(set) var fitBounds: MKMapRect?
    /// Called on the main actor after a content swap that was prepared off it.
    public var onApplied: (@MainActor () -> Void)?

    /// Hands the model's content to the renderers when its revision changed. The tile renderer is told at once
    /// (tiles on or off, their clip). The glow content is swapped at once when anything that reshapes lines
    /// already drawn changed (`Base`: a deletion, a zone, a deleted area, the level, tile mode), so nothing
    /// removed stays drawn; otherwise (pending points, today's read) it is built and compared off the main
    /// actor and swapped when ready, repainting only the areas whose lines changed (M2, M4).
    public func refresh(_ model: MapModel, wantsBounds: Bool) {
        let revision = model.contentRevision
        guard revision != requested || revision == 0 else { return }
        requested = revision
        MapPerf.measure(.mainPrep) {
            let tiled = model.drawsFromTiles
            let clipCircles = model.clipCircles
            // With tiles on, the glow overlay gets today and the pending points only, never the history.
            let days = model.locallyDrawnDays(today: MapTileMode.today())
            tileRenderer?.show(
                enabled: tiled, clipCircles: clipCircles, revision: revision, generation: model.drawGeneration)
            // The bounds only serve the one-off fit; with tiles on they come from the hub's tile summary,
            // or are walked without an index from a hub without it.
            let tileBounds = wantsBounds && tiled ? Self.tileModeBounds(model) : nil
            let nextBase = Base(generation: model.drawGeneration, level: model.displayedLevel, tiled: tiled)
            let sameBase = nextBase == base
            base = nextBase
            cancelPreparation()
            guard sameBase else {
                let next = GlowOverlayContent(days: days, clipCircles: clipCircles, revision: revision)
                apply(next, changedAreas: nil, bounds: wantsBounds ? (tileBounds ?? next.bounds) : nil)
                return
            }
            let previous = content
            let work = Task.detached(priority: .userInitiated) { () -> Prepared? in
                // Both loops check for cancellation as they go, so superseded work stops early (APP-10).
                guard let next = GlowOverlayContent.prepared(
                    days: days, clipCircles: clipCircles, revision: revision, cancelled: { Task.isCancelled })
                else { return nil }
                let changedAreas = next.changedAreas(from: previous) { Task.isCancelled }
                guard !Task.isCancelled else { return nil }
                return Prepared(content: next, changedAreas: changedAreas, bounds: wantsBounds ? (tileBounds ?? next.bounds) : nil)
            }
            preparationWork = work
            preparation = Task { [weak self] in
                let prepared = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                guard let self, let prepared, !Task.isCancelled, self.requested == revision else { return }
                MapPerf.measure(.mainPrep) {
                    self.apply(prepared.content, changedAreas: prepared.changedAreas, bounds: prepared.bounds)
                }
                self.onApplied?()
            }
        }
    }

    private func cancelPreparation() {
        preparation?.cancel()
        preparationWork?.cancel()
    }

    struct Prepared: Sendable {
        var content: GlowOverlayContent
        var changedAreas: [MKMapRect]?
        var bounds: MKMapRect?
    }

    private func apply(_ next: GlowOverlayContent, changedAreas: [MKMapRect]?, bounds: MKMapRect?) {
        content = next
        glowRenderer.show(next, changedAreas: changedAreas)
        if let bounds { fitBounds = bounds }
    }

    /// The camera settled at `zoomScale` (screen points per map point): tile loads for other zooms are dropped.
    public func cameraMoved(zoomScale: MKZoomScale) { tileRenderer?.cameraMoved(zoomScale: zoomScale) }

    /// Stops every tile load and preparation (the map went away).
    public func stop() {
        cancelPreparation()
        tileRenderer?.stopLoading()
    }

    /// The fit with tiles on: the summary's box (with what the phone strokes itself), or the loaded days.
    static func tileModeBounds(_ model: MapModel) -> MKMapRect {
        let local = GlowOverlayContent.bounds(of: model.allDays + model.visiblePending)
        guard let box = model.tileSummaryBounds else { return local }
        let corners = [
            MKMapPoint(CLLocationCoordinate2D(latitude: box.north, longitude: box.west)),
            MKMapPoint(CLLocationCoordinate2D(latitude: box.south, longitude: box.east))
        ]
        let rect = MKMapRect(
            x: min(corners[0].x, corners[1].x), y: min(corners[0].y, corners[1].y),
            width: abs(corners[1].x - corners[0].x), height: abs(corners[1].y - corners[0].y))
        return rect.union(local)
    }
}
#endif
