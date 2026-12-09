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

    /// Swaps the drawn content when the model's revision changed. Returns the bounds of every route for the
    /// first fit when `wantsBounds` and the content changed, nil otherwise.
    @discardableResult
    public func refresh(_ model: MapModel, wantsBounds: Bool) -> MKMapRect? {
        guard glowRenderer.revision != model.contentRevision || model.contentRevision == 0 else { return nil }
        return MapPerf.measure(.mainPrep) {
            let tiled = model.drawsFromTiles
            let clipCircles = model.clipCircles
            // With tiles on, the glow overlay gets today and the pending points only, never the history.
            let content = GlowOverlayContent(
                days: model.locallyDrawnDays(today: MapTileMode.today()), clipCircles: clipCircles,
                revision: model.contentRevision)
            glowRenderer.show(content)
            tileRenderer?.show(enabled: tiled, clipCircles: clipCircles, revision: model.contentRevision)
            // The bounds only serve the one-off fit; with tiles on they come from the hub's tile summary,
            // or are walked without an index from a hub without it.
            guard wantsBounds else { return nil }
            return tiled ? Self.tileModeBounds(model) : content.bounds
        }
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
