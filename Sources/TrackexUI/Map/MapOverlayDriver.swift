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
    /// The bounds of every route, for the first fit: set with each content swap asked for with `wantsBounds`, and
    /// dropped with the drawing they belong to. The camera takes them through `firstFitBounds`.
    public private(set) var fitBounds: MKMapRect?
    /// The days whose hub copy the tile renderer was last told to leave out, so the return control asks about the same ink.
    private(set) var hiddenDays: Set<LocalDay> = []
    /// The box of the lines on the phone for `tileModeBounds`, worked out with the content off the main actor: those
    /// it strokes itself, or every loaded line while the hub sent no box of its own.
    private(set) var localBounds = MKMapRect.null
    /// The box of the visible tile segments, kept because `tileModeBounds` is asked for after every camera move and
    /// every tile that arrives.
    var tileBounds: TileBounds?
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
            // Tiles carry no times, so they wait for the rules too: with the rules unknown nothing is drawn.
            let tiled = model.drawsFromTiles && model.rulesConfirmed
            let wantsBounds = wantsBounds && model.rulesConfirmed
            let clipCircles = model.clipCircles
            // With tiles on, the glow overlay gets today and the pending points only, never the history.
            let days = model.locallyDrawnDays(today: MapTileMode.today())
            hiddenDays = model.hubCopiesHidden(today: MapTileMode.today())
            tileRenderer?.show(
                enabled: tiled, clipCircles: clipCircles, revision: revision,
                generation: model.drawGeneration + model.tileRepaints,
                hiddenDays: hiddenDays)
            // With tiles on, the bounds come from the hub's tile summary, or are walked without an index from a hub
            // without it.
            let loaded = tiled && model.tileSummaryBounds == nil ? model.allDays + model.visiblePending : nil
            let nextBase = Base(generation: model.drawGeneration, level: model.displayedLevel, tiled: tiled)
            let sameBase = nextBase == base
            let previousBase = base
            base = nextBase
            cancelPreparation()
            // A deletion, a zone, a deleted area or a new tile answer must not leave a removed line drawn while the
            // new content is built, so the old content goes at once; a level change alone keeps it until the new
            // one is ready, so zooming does not blink.
            if !sameBase, previousBase == nil || previousBase?.generation != nextBase.generation
                || previousBase?.tiled != nextBase.tiled {
                apply(.empty, changedAreas: nil, localBounds: .null)
                // A first fit still waiting for the controls' size must not frame what was just withdrawn.
                fitBounds = nil
            }
            let previous = content
            let work = Task.detached(priority: .userInitiated) { () -> Prepared? in
                // Both loops check for cancellation as they go, so superseded work stops early (APP-10). A new base
                // is built and swapped whole off the main actor (#301); the same base repaints only what changed.
                guard let next = GlowOverlayContent.prepared(
                    days: days, clipCircles: clipCircles, revision: revision, cancelled: { Task.isCancelled })
                else { return nil }
                let changedAreas = sameBase ? next.changedAreas(from: previous) { Task.isCancelled } : nil
                let localBounds = loaded.map { days in
                    GlowOverlayContent.bounds(of: days, clipCircles: clipCircles) { Task.isCancelled }
                } ?? next.visibleBounds
                guard !Task.isCancelled else { return nil }
                return Prepared(content: next, changedAreas: changedAreas, localBounds: localBounds)
            }
            preparationWork = work
            preparation = Task { [weak self, weak model] in
                let prepared = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
                guard let self, let model, let prepared, !Task.isCancelled, self.requested == revision else { return }
                MapPerf.measure(.mainPrep) {
                    self.apply(prepared.content, changedAreas: prepared.changedAreas, localBounds: prepared.localBounds)
                    // The bounds only serve the one-off fit.
                    if wantsBounds { self.fitBounds = self.routeBounds(model) }
                }
                self.onApplied?()
            }
        }
    }

    /// The box the first fit may frame now, nil while there is none: only under confirmed rules, and only while the
    /// drawing it was worked out for is the model's latest, so routes withdrawn since are never framed.
    func firstFitBounds(_ model: MapModel) -> MKMapRect? {
        guard model.rulesConfirmed, requested == model.contentRevision, let fitBounds, !fitBounds.isNull else { return nil }
        return fitBounds
    }

    private func cancelPreparation() {
        preparation?.cancel()
        preparationWork?.cancel()
    }

    struct Prepared: Sendable {
        var content: GlowOverlayContent
        var changedAreas: [MKMapRect]?
        var localBounds: MKMapRect
    }

    private func apply(_ next: GlowOverlayContent, changedAreas: [MKMapRect]?, localBounds: MKMapRect) {
        content = next
        self.localBounds = localBounds
        glowRenderer.show(next, changedAreas: changedAreas)
    }

    /// The camera settled at `zoomScale` (screen points per map point): tile loads for other zooms are dropped.
    public func cameraMoved(zoomScale: MKZoomScale) { tileRenderer?.cameraMoved(zoomScale: zoomScale) }

    /// Stops every tile load and preparation (the map went away).
    public func stop() {
        cancelPreparation()
        tileRenderer?.stopLoading()
    }

    /// The fit with tiles on: the summary's box (with what the phone strokes itself), or the loaded days.
    func tileModeBounds(_ model: MapModel) -> MKMapRect {
        let circles = model.clipCircles
        guard let box = model.tileSummaryBounds else { return localBounds }
        let corners = [
            MKMapPoint(CLLocationCoordinate2D(latitude: box.north, longitude: box.west)),
            MKMapPoint(CLLocationCoordinate2D(latitude: box.south, longitude: box.east))
        ]
        let rect = MKMapRect(
            x: min(corners[0].x, corners[1].x), y: min(corners[0].y, corners[1].y),
            width: abs(corners[1].x - corners[0].x), height: abs(corners[1].y - corners[0].y))
        // A summary box wholly under one clip circle holds nothing that is drawn (#296).
        let hidden = circles.contains { circle in
            let ends = [(box.north, box.west), (box.north, box.east), (box.south, box.west), (box.south, box.east)]
            return ends.allSatisfy {
                MapHitTest.distance(circle.centre, Coordinate(latitude: $0.0, longitude: $0.1)) < circle.radiusMetres
            }
        }
        if hidden { return localBounds }
        // A zone that only partly covers the box would leave the hidden part in the frame: from the visible segments
        // in memory when they are all there, otherwise the box (a later "Show My Routes" finds the tiles in memory).
        if !circles.isEmpty, Self.zoneReaches(rect, masks: DayRouteFraming.masks(for: circles)),
           let tiles = model.routeTiles, let visible = visibleTileBounds(in: rect, clipCircles: circles, tiles: tiles) {
            return visible.union(localBounds)
        }
        return rect.union(localBounds)
    }
}
#endif
