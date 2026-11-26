// Source: teslatlas-service (app/Teslatlas/UI/Views/DriveReplayMapView.swift), AGPL-3.0-only.
// The MKMapView wrapper pattern, without replay, camera follow or flyover.
#if os(iOS)
import MapKit
import SwiftUI
import TrackexCore
import UIKit

/// The all-time map: a muted dark `MKMapView` under the neutral `MapVeilOverlay`, with one `GlowOverlay`,
/// drawn by `GlowOverlayRenderer` from the model's visible days and clip circles. Zoom changes pick the simplification level; a
/// tap opens the day of the line under it.
public struct GlowMapView: UIViewRepresentable {
    let model: MapModel
    let renderer: any GlowRendering
    /// The model's `contentRevision`, read here so SwiftUI updates the view when it changes.
    let revision: Int
    /// What VoiceOver reads after "map.view": loading, failed, empty, saved history or the day count.
    let spokenState: String?

    /// Finger-sized hit radius, in points.
    static let tapTolerancePoints = CGFloat(RouteTileHitTest.tolerancePoints)

    public init(model: MapModel, renderer: any GlowRendering, spokenState: String? = nil) {
        self.model = model
        self.renderer = renderer
        self.spokenState = spokenState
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
        context.coordinator.spokenState = spokenState
        context.coordinator.updateAccessibilityValue(on: mapView)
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
        /// What VoiceOver reads; a UI-test launch adds the camera scale after it (`updateAccessibilityValue`).
        var spokenState: String?
        /// Launch argument the UI tests already pass (`LocationSetting.uiTestArgument`); it only exists in
        /// debug builds that a test launched, so the camera scale is never exposed to a user.
        private static let exposesCameraScale: Bool = {
            #if DEBUG
            ProcessInfo.processInfo.arguments.contains("-trackexUITestLocation")
            #else
            false
            #endif
        }()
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
            MapVeilOverlay.install(on: mapView)  // under the routes: added first at the same level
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
                let clipCircles = model.clipCircles
                // With tiles on, the glow overlay gets today and the pending points only, never the history.
                let content = GlowOverlayContent(
                    days: model.locallyDrawnDays(today: MapTileMode.today()), clipCircles: clipCircles,
                    revision: model.contentRevision)
                glowRenderer.show(content)
                tileRenderer?.show(enabled: tiled, clipCircles: clipCircles, revision: model.contentRevision)
                // The bounds only serve the one-off fit; with tiles on they come from the hub's tile summary,
                // or are walked without an index from a hub without it.
                if !didFitRoutes {
                    routeBounds = tiled ? Self.tileModeBounds(model) : content.bounds
                }
            }
            fitRoutesOnce(on: mapView)
        }

        /// The fit with tiles on: the summary's box (with what the phone strokes itself), or the loaded days.
        @MainActor static func tileModeBounds(_ model: MapModel) -> MKMapRect {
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

        /// The first time there are routes and the view has a size, shows all of them.
        private func fitRoutesOnce(on mapView: MKMapView) {
            guard !didFitRoutes, !routeBounds.isNull, mapView.bounds.width > 0 else { return }
            didFitRoutes = true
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

        /// The spoken state, then `; zoom <metres per point>` in UI-test launches so a test can tell the camera
        /// zoomed in or out. VoiceOver-visible text is unchanged otherwise; invisible on screen either way.
        func updateAccessibilityValue(on mapView: MKMapView) {
            guard let spokenState else { return }
            if Self.exposesCameraScale {
                mapView.accessibilityValue = spokenState + "; zoom " + String(format: "%.3f", metresPerPoint(mapView))
            } else {
                mapView.accessibilityValue = spokenState
            }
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
            if overlay is MapVeilOverlay { return MapVeilRenderer(overlay: overlay) }
            return MKOverlayRenderer(overlay: overlay)
        }

        public func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            fitRoutesOnce(on: mapView)
            updateAccessibilityValue(on: mapView)
            let metresPerPoint = metresPerPoint(mapView)
            let model = model
            Task { await model.zoomChanged(metresPerPoint: metresPerPoint) }
        }
    }
}
#endif
