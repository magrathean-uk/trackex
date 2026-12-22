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
    /// The model's `framingRequest`, read here so SwiftUI updates the view when "Show My Routes" is tapped.
    let framingRequest: Int
    /// What the map's controls, notices and attribution cover at each edge, measured by the host view (#298);
    /// nil keeps the fixed padding. Read when a fit happens (the first one, "Show My Routes"): a change alone
    /// never moves the camera, so expanding the key does not undo a deliberate pan.
    var occupiedInsets: MapFitInsets?
    /// The host measures its controls: the first fit waits for `occupiedInsets` instead of using the fixed padding.
    var awaitsInsets: Bool

    /// Finger-sized hit radius, in points.
    static let tapTolerancePoints = CGFloat(RouteTileHitTest.tolerancePoints)

    public init(
        model: MapModel, renderer: any GlowRendering, spokenState: String? = nil, occupiedInsets: MapFitInsets? = nil,
        awaitsInsets: Bool = false
    ) {
        self.awaitsInsets = awaitsInsets
        self.model = model
        self.renderer = renderer
        self.spokenState = spokenState
        self.occupiedInsets = occupiedInsets
        revision = model.contentRevision
        framingRequest = model.framingRequest
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(model: model, renderer: renderer)
    }

    public func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
        Self.applyMapDefaults(to: mapView)
        mapView.accessibilityIdentifier = "map.view"
        context.coordinator.attach(to: mapView)
        context.coordinator.installCompass(on: mapView)
        return mapView
    }

    public func updateUIView(_ mapView: MKMapView, context: Context) {
        context.coordinator.model = model
        context.coordinator.spokenState = spokenState
        context.coordinator.occupiedInsets = occupiedInsets
        context.coordinator.awaitsInsets = awaitsInsets
        context.coordinator.placeCompass(on: mapView)
        context.coordinator.updateAccessibilityValue(on: mapView)
        context.coordinator.refresh(mapView)
        context.coordinator.frameRoutesIfAsked(framingRequest, on: mapView)
    }

    public static func dismantleUIView(_ mapView: MKMapView, coordinator: Coordinator) {
        mapView.delegate = nil
        coordinator.stop()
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
        /// The glow and tile overlays and what they show (`MapOverlayDriver`).
        private let driver: MapOverlayDriver
        private var didFitRoutes = false
        private var routeBounds = MKMapRect.null
        /// The `framingRequest` last framed for.
        private var framedRequest = 0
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
        /// What the controls cover, as last measured (`GlowMapView.occupiedInsets`).
        var occupiedInsets: MapFitInsets?
        var awaitsInsets = false
        /// The system compass button and the constraint that keeps it under the notices.
        private var compassBelowNotices: NSLayoutConstraint?

        /// A native `MKCompassButton`, shown only while the map is rotated (`.adaptive`): the way back to north,
        /// since the map can be rotated by two fingers and the built-in compass is off.
        func installCompass(on mapView: MKMapView) {
            let compass = MKCompassButton(mapView: mapView)
            compass.compassVisibility = .adaptive
            compass.translatesAutoresizingMaskIntoConstraints = false
            mapView.addSubview(compass)
            let belowNotices = compass.topAnchor.constraint(greaterThanOrEqualTo: mapView.topAnchor, constant: 0)
            compassBelowNotices = belowNotices
            NSLayoutConstraint.activate([
                compass.topAnchor.constraint(greaterThanOrEqualTo: mapView.safeAreaLayoutGuide.topAnchor, constant: 8),
                belowNotices,
                compass.trailingAnchor.constraint(equalTo: mapView.safeAreaLayoutGuide.trailingAnchor, constant: -16)
            ])
        }

        /// Keeps the compass below whatever the host measured at the top edge.
        func placeCompass(on mapView: MKMapView) {
            let constant = CGFloat(occupiedInsets?.top ?? 0) + 8
            guard let constraint = compassBelowNotices, constraint.constant != constant else { return }
            constraint.constant = constant
        }

        /// Space the map's own controls cover, so a fitted route is not hidden under them: the measured edges and
        /// the safe area through `MapFitLayout`, or the old fixed padding until something is measured.
        private func fitPadding(for mapView: MKMapView) -> UIEdgeInsets {
            let safe = mapView.safeAreaInsets
            let padding = MapFitLayout.padding(
                size: (Double(mapView.bounds.width), Double(mapView.bounds.height)),
                safeArea: MapFitInsets(top: safe.top, leading: safe.left, bottom: safe.bottom, trailing: safe.right),
                occupied: occupiedInsets)
            return UIEdgeInsets(top: padding.top, left: padding.leading, bottom: padding.bottom, right: padding.trailing)
        }

        init(model: MapModel, renderer: any GlowRendering) {
            self.model = model
            driver = MapOverlayDriver(model: model, renderer: renderer)
        }

        func attach(to mapView: MKMapView) {
            // The renderer delegate must be in place before the overlay is added, or MapKit caches
            // an empty renderer.
            mapView.delegate = self
            // A content swap prepared off the main actor lands later: the first fit may wait for it.
            driver.onApplied = { [weak self, weak mapView] in
                guard let self, let mapView else { return }
                self.takeFitBounds()
                self.fitRoutesOnce(on: mapView)
                self.updateRoutesInView(mapView)
            }
            // A tile arriving may be the first word on what the view holds (APP-12).
            driver.tileRenderer?.onTilesArrived = { [weak self, weak mapView] in
                guard let self, let mapView else { return }
                self.updateRoutesInView(mapView)
            }
            driver.tileRenderer?.onTileCoverage = { [weak self] missing in self?.model.noteTileCoverage(missing: missing) }
            MapVeilOverlay.install(on: mapView)  // under the routes: added first at the same level
            if driver.tileRenderer != nil { mapView.addOverlay(driver.tileOverlay, level: .aboveRoads) }
            mapView.addOverlay(driver.glowOverlay, level: .aboveRoads)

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

        /// Stops every tile load (the map went away).
        func stop() { driver.stop() }

        /// Swaps the drawn content when the model's revision changed, then fits the routes once.
        func refresh(_ mapView: MKMapView) {
            driver.refresh(model, wantsBounds: !didFitRoutes)
            takeFitBounds()
            fitRoutesOnce(on: mapView)
            updateRoutesInView(mapView)
        }

        /// "Show My Routes" (A2) was tapped: frames every route the map draws, animated.
        func frameRoutesIfAsked(_ request: Int, on mapView: MKMapView) {
            guard request != framedRequest else { return }
            framedRequest = request
            let bounds = driver.routeBounds(model)
            guard !bounds.isNull, mapView.bounds.width > 0 else { return }
            fit(bounds, on: mapView, animated: !UIAccessibility.isReduceMotionEnabled)
        }

        /// Tells the model whether any route is in view (A2), after the camera moved or the content changed.
        func updateRoutesInView(_ mapView: MKMapView) {
            guard mapView.bounds.width > 0, mapView.visibleMapRect.width > 0 else { return }
            let rect = mapView.visibleMapRect
            let zoomScale = MKZoomScale(Double(mapView.bounds.width) / rect.width)
            let shows = MapRoutesReturn.shows(
                visible: rect, routeBounds: driver.routeBounds(model),
                drawnInView: driver.routesDrawn(in: rect, zoomScale: zoomScale, model: model))
            // Set after the current view update, which may be the one that called this.
            guard model.routesOutOfView != shows else { return }
            let model = model
            Task { @MainActor in model.routesOutOfView = shows }
        }

        private func takeFitBounds() {
            if !didFitRoutes, let bounds = driver.fitBounds { routeBounds = bounds }
        }

        /// The first time there are routes and the view has a size, shows all of them.
        private func fitRoutesOnce(on mapView: MKMapView) {
            guard MapFitLayout.initialFitReady(
                alreadyFitted: didFitRoutes, hasBounds: !routeBounds.isNull, width: Double(mapView.bounds.width),
                awaitsInsets: awaitsInsets, hasInsets: occupiedInsets != nil) else { return }
            didFitRoutes = true
            fit(routeBounds, on: mapView, animated: false)
        }

        private func fit(_ rect: MKMapRect, on mapView: MKMapView, animated: Bool) {
            // A single point or a short route still gets a readable neighbourhood around it.
            let minimum = MKMapPointsPerMeterAtLatitude(rect.origin.coordinate.latitude) * 1_000
            let width = max(rect.width, minimum)
            let height = max(rect.height, minimum)
            let padded = MKMapRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height)
            mapView.setVisibleMapRect(padded, edgePadding: fitPadding(for: mapView), animated: animated)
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
            if overlay === driver.glowOverlay { return driver.glowRenderer }
            if overlay === driver.tileOverlay, let tileRenderer = driver.tileRenderer { return tileRenderer }
            if overlay is MapVeilOverlay { return MapVeilRenderer(overlay: overlay) }
            return MKOverlayRenderer(overlay: overlay)
        }

        public func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            fitRoutesOnce(on: mapView)
            updateAccessibilityValue(on: mapView)
            if mapView.bounds.width > 0, mapView.visibleMapRect.width > 0 {
                driver.cameraMoved(zoomScale: MKZoomScale(Double(mapView.bounds.width) / mapView.visibleMapRect.width))
            }
            updateRoutesInView(mapView)
            let metresPerPoint = metresPerPoint(mapView)
            let model = model
            Task { await model.zoomChanged(metresPerPoint: metresPerPoint) }
        }
    }
}
#endif
