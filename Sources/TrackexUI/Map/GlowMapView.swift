// Source: teslatlas-service (app/Teslatlas/UI/Views/DriveReplayMapView.swift), AGPL-3.0-only.
// The MKMapView wrapper pattern, without replay, camera follow or flyover.
#if os(iOS)
import MapKit
import SwiftUI
import TrackexCore
import UIKit

/// The all-time map: a muted dark `MKMapView` with one `GlowOverlay`, drawn by `GlowOverlayRenderer`
/// from the model's visible days and clip circles. Zoom changes pick the simplification level; a
/// tap opens the day of the line under it.
public struct GlowMapView: UIViewRepresentable {
    let model: MapModel
    let renderer: any GlowRendering
    /// The model's `contentRevision`, read here so SwiftUI updates the view when it changes.
    let revision: Int

    /// Finger-sized hit radius, in points.
    static let tapTolerancePoints = CGFloat(RouteTileHitTest.tolerancePoints)

    public init(model: MapModel, renderer: any GlowRendering) {
        self.model = model
        self.renderer = renderer
        revision = model.contentRevision
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(model: model, renderer: renderer)
    }

    public func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
        Self.applyMapDefaults(to: mapView)
        mapView.accessibilityIdentifier = "map.view"
        context.coordinator.attach(to: mapView)
        return mapView
    }

    public func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.model = model
        context.coordinator.refresh(mapView)
    }

    public static func dismantleUIView(_ mapView: MKMapView, coordinator: Coordinator) {
        mapView.delegate = nil
    }

    /// Muted dark standard map without points of interest, traffic, buildings or pitch.
    static func applyMapDefaults(to mapView: MKMapView) {
        let configuration = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .muted)
        configuration.pointOfInterestFilter = .excludingAll
        configuration.showsTraffic = false
        mapView.preferredConfiguration = configuration
        mapView.overrideUserInterfaceStyle = .dark
        mapView.showsBuildings = false
        mapView.showsCompass = false
        mapView.showsScale = false
        mapView.showsUserLocation = false
        mapView.isPitchEnabled = false
        mapView.isRotateEnabled = true
        mapView.isScrollEnabled = true
        mapView.isZoomEnabled = true
    }

    @MainActor
    public final class Coordinator: NSObject, MKMapViewDelegate, UIGestureRecognizerDelegate {
        var model: MapModel
        private let overlay = GlowOverlay()
        private let glowRenderer: GlowOverlayRenderer
        /// Hub route tiles under the glow lines, when the model has a tile source (`MapTiles.swift`).
        private let tileOverlay = RouteTileOverlay()
        private let tileRenderer: RouteTileOverlayRenderer?
        private var didFitRoutes = false
        private var routeBounds = MKMapRect.null
        private var seenFitRequest = 0
        /// Space the map's own controls cover, so a fitted route is not hidden under them.
        private static let fitPadding = UIEdgeInsets(top: 120, left: 32, bottom: 160, right: 32)

        init(model: MapModel, renderer: any GlowRendering) {
            self.model = model
            glowRenderer = GlowOverlayRenderer(overlay: overlay, renderer: renderer)
            if let tiles = model.routeTiles {
                tileRenderer = RouteTileOverlayRenderer(overlay: tileOverlay, tiles: tiles)
            } else {
                tileRenderer = nil
            }
        }

        func attach(to mapView: MKMapView) {
            // The renderer delegate must be in place before the overlay is added, or MapKit caches
            // an empty renderer.
            mapView.delegate = self
            if tileRenderer != nil { mapView.addOverlay(tileOverlay, level: .aboveRoads) }
            mapView.addOverlay(overlay, level: .aboveRoads)

            // A single tap waits for a double tap to fail, so double-tap zoom never opens a day.
            let doubleTap = UITapGestureRecognizer(target: nil, action: nil)
            doubleTap.numberOfTapsRequired = 2
            doubleTap.cancelsTouchesInView = false
            doubleTap.delegate = self
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
            tap.require(toFail: doubleTap)
            tap.delegate = self
            mapView.addGestureRecognizer(doubleTap)
            mapView.addGestureRecognizer(tap)
            refresh(mapView)
        }

        /// Swaps the drawn content when the model's revision changed, then fits the routes once.
        func refresh(_ mapView: MKMapView) {
            if glowRenderer.revision != model.contentRevision || model.contentRevision == 0 {
                let tiled = model.drawsFromTiles
                let content = GlowOverlayContent(
                    days: model.locallyDrawnDays(today: MapTileMode.today()), clipCircles: model.clipCircles,
                    colourBySpeed: model.colourBySpeed, revision: model.contentRevision)
                glowRenderer.show(content)
                tileRenderer?.show(
                    enabled: tiled, clipCircles: model.clipCircles, colourBySpeed: model.colourBySpeed,
                    revision: model.contentRevision)
                routeBounds = tiled ? GlowOverlayContent(
                    days: model.visibleDays + model.visiblePending, clipCircles: [], colourBySpeed: false,
                    revision: 0).bounds : content.bounds
            }
            fitRoutesOnce(on: mapView)
            fitForFilterChange(on: mapView)
        }

        /// After the period filter changed, moves the camera to the chosen routes, but only when they are
        /// not already inside the visible map, so a zoom and pan the owner chose is not fought.
        private func fitForFilterChange(on mapView: MKMapView) {
            guard model.fitRequest != seenFitRequest else { return }
            // Until the first fit has happened the first fit shows the routes.
            guard didFitRoutes else {
                seenFitRequest = model.fitRequest
                return
            }
            seenFitRequest = model.fitRequest
            guard !routeBounds.isNull, mapView.bounds.width > 0, !isInsideVisibleArea(routeBounds, of: mapView) else {
                return
            }
            fit(routeBounds, on: mapView, animated: true)
        }

        /// True when `rect` lies inside the visible map, less the margins the controls cover. The corners
        /// are tested in screen points, so a rotated map (whose `visibleMapRect` is the larger bounding
        /// rectangle of the turned view) does not count an off-screen corner as visible.
        private func isInsideVisibleArea(_ rect: MKMapRect, of mapView: MKMapView) -> Bool {
            let padding = Self.fitPadding
            let size = mapView.bounds.size
            var inner = mapView.bounds
            if size.width > padding.left + padding.right, size.height > padding.top + padding.bottom {
                inner = mapView.bounds.inset(by: padding)
            }
            let corners = [
                MKMapPoint(x: rect.minX, y: rect.minY), MKMapPoint(x: rect.maxX, y: rect.minY),
                MKMapPoint(x: rect.maxX, y: rect.maxY), MKMapPoint(x: rect.minX, y: rect.maxY)
            ]
            return corners.allSatisfy { inner.contains(mapView.convert($0.coordinate, toPointTo: mapView)) }
        }

        /// The first time there are routes and the view has a size, shows all of them.
        private func fitRoutesOnce(on mapView: MKMapView) {
            guard !didFitRoutes, !routeBounds.isNull, mapView.bounds.width > 0 else { return }
            didFitRoutes = true
            seenFitRequest = model.fitRequest
            fit(routeBounds, on: mapView, animated: false)
        }

        private func fit(_ rect: MKMapRect, on mapView: MKMapView, animated: Bool) {
            // A single point or a short route still gets a readable neighbourhood around it.
            let minimum = MKMapPointsPerMeterAtLatitude(rect.origin.coordinate.latitude) * 1_000
            let width = max(rect.width, minimum)
            let height = max(rect.height, minimum)
            let padded = MKMapRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
            mapView.setVisibleMapRect(padded, edgePadding: Self.fitPadding, animated: animated)
        }

        /// Metres of ground per screen point at the centre of the view.
        private func metresPerPoint(_ mapView: MKMapView) -> Double {
            guard mapView.bounds.width > 0 else { return 0 }
            let rect = mapView.visibleMapRect
            let metres = rect.width / MKMapPointsPerMeterAtLatitude(mapView.centerCoordinate.latitude)
            return metres / Double(mapView.bounds.width)
        }

        @objc private func tapped(_ recogniser: UITapGestureRecognizer) {
            guard recogniser.state == .ended, let mapView = recogniser.view as? MKMapView else { return }
            let coordinate = mapView.convert(recogniser.location(in: mapView), toCoordinateFrom: mapView)
            model.open(
                at: Coordinate(latitude: coordinate.latitude, longitude: coordinate.longitude),
                toleranceMetres: metresPerPoint(mapView) * Double(GlowMapView.tapTolerancePoints))
        }

        public func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool { true }

        public func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if overlay === self.overlay { return glowRenderer }
            if overlay === tileOverlay, let tileRenderer { return tileRenderer }
            return MKOverlayRenderer(overlay: overlay)
        }

        public func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            fitRoutesOnce(on: mapView)
            let metresPerPoint = metresPerPoint(mapView)
            let model = model
            Task { await model.zoomChanged(metresPerPoint: metresPerPoint) }
        }
    }
}
#endif
