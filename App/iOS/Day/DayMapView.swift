import MapKit
import SwiftUI
import TrackexCore
import TrackexUI
import UIKit

/// The day as a full map: the muted dark, veiled `MKMapView` of the main map, fitted to the day's route
/// clear of the chrome, with the route drawn by `GlowRenderCore` in the day style, coloured by
/// speed and with every clip circle cut out. The route is fitted again whenever what it frames changes (the route,
/// the map's size, a notice, the sheet's settled height), unless the owner has moved the camera; the camera from
/// before the sheet comes back when it closes, if the owner has not moved it meanwhile (#304).
struct DayMapView: UIViewRepresentable {
    let day: LocalDay
    let lines: [TrackLine]
    let clipCircles: [ZoneCircle]
    /// Where the day's trips start and end (`DayModel.tripMarks`).
    let marks: [DayTripMark]
    /// The lines prepared once for this read of the day and its rules (`DayModel.routeIndex`).
    let routeIndex: DayRouteIndex
    /// Space the floating chrome covers; the route is fitted inside the rest.
    let chromeInsets: UIEdgeInsets
    /// Where the moment read on the speed chart was; nil while no finger is on it.
    var scrubPlace: DayScrubPlace?
    /// The settled height of Day details from the screen's bottom edge; nil while it is closed.
    var sheetHeight: CGFloat?
    /// False under Reduce Motion: refits and the camera restore are not animated.
    var animated = true

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView(frame: .zero)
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
        context.coordinator.attach(to: mapView)
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        // MapKit keeps its logo and "Legal" link above the bottom layout margin, so the strip never covers them.
        // With Day details open, they stay in the map above the sheet.
        mapView.layoutMargins = UIEdgeInsets(top: 0, left: 0, bottom: sheetHeight ?? chromeInsets.bottom, right: 0)
        context.coordinator.animated = animated
        context.coordinator.show(
            DayOverlayContent(
                day: day, lines: lines, clipCircles: clipCircles, marks: marks, index: routeIndex),
            insets: chromeInsets, sheetHeight: sheetHeight, on: mapView)
        context.coordinator.scrubMark.show(scrubPlace, on: mapView)
    }

    static func dismantleUIView(_ mapView: MKMapView, coordinator: Coordinator) {
        mapView.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        private let overlay = GlowOverlay()
        private lazy var renderer = DayOverlayRenderer(overlay: overlay, renderer: GlowRenderCore())
        private var routeBounds = MKMapRect.null
        private var insets = UIEdgeInsets.zero
        private var sheetHeight: CGFloat?
        /// When to fit, keep and restore the camera (#304): keyed on the route's bounds, the map's size, the occupied
        /// edges and the sheet height, and silent once the owner has moved the camera.
        private var plan = DayCameraPlan()
        /// The camera from before the sheet opened, to return to when it closes untouched.
        private var cameraBeforeSheet: MKMapCamera?
        let scrubMark = DayScrubMark()
        var animated = true

        func attach(to mapView: MKMapView) {
            // The delegate must be in place before the overlay is added, or MapKit caches an empty renderer.
            mapView.delegate = self
            MapVeilOverlay.install(on: mapView)  // under the route: added first at the same level
            mapView.addOverlay(overlay, level: .aboveRoads)
        }

        /// Swaps the drawn route when it changed, then lets the plan decide whether to fit above the sheet, keep the
        /// camera to return to, or put it back.
        func show(_ content: DayOverlayContent, insets: UIEdgeInsets, sheetHeight: CGFloat?, on mapView: MKMapView) {
            if renderer.show(content) {
                // Only drawn route may move the camera (#172). When a zone now hides all of it, the earlier fit
                // and the camera kept for the sheet both frame hidden route: drop them for the whole world.
                let visible = DayRouteFraming.visibleBounds(of: content.lines, clipCircles: content.clipCircles)
                if visible.isNull, !routeBounds.isNull {
                    cameraBeforeSheet = nil
                    mapView.setVisibleMapRect(.world, animated: false)
                }
                routeBounds = visible
            }
            self.insets = insets
            self.sheetHeight = sheetHeight
            evaluate(on: mapView)
        }

        /// Asks the plan what the current frame needs and acts on it. Also called when the map's region changes, which
        /// is how a first layout or a rotation that SwiftUI does not report as an update is noticed.
        private func evaluate(on mapView: MKMapView) {
            let step = plan.update(fitKey(insets: insets, sheetHeight: sheetHeight, on: mapView))
            if step.saveCamera { cameraBeforeSheet = mapView.camera.copy() as? MKMapCamera }
            if step.restoreCamera, let camera = cameraBeforeSheet {
                mapView.setCamera(camera, animated: animated)
            }
            if step.restoreCamera || sheetHeight == nil { cameraBeforeSheet = nil }
            if step.fit { fit(on: mapView, sheetHeight: sheetHeight) }
        }

        private func fitKey(insets: UIEdgeInsets, sheetHeight: CGFloat?, on mapView: MKMapView) -> DayFitKey {
            let bounds = routeBounds.isNull ? nil : DayFitKey.Bounds(
                x: routeBounds.origin.x, y: routeBounds.origin.y, width: routeBounds.width, height: routeBounds.height)
            return DayFitKey(
                bounds: bounds, viewport: mapView.bounds.size,
                insets: DayFitKey.Edges(top: insets.top, left: insets.left, bottom: insets.bottom, right: insets.right),
                sheetHeight: sheetHeight)
        }

        private func fit(on mapView: MKMapView, sheetHeight: CGFloat?) {
            var padding = insets
            if let sheetHeight { padding.bottom = sheetHeight + MagraSpace.m }
            // Too little map left above the sheet: leave the camera where it is.
            guard DayFitKey.hasRouteRoom(
                viewportHeight: mapView.bounds.height, topInset: padding.top, bottomInset: padding.bottom) else { return }
            // A single point or a short route still gets a readable neighbourhood around it.
            let minimum = MKMapPointsPerMeterAtLatitude(routeBounds.origin.coordinate.latitude) * 500
            let width = max(routeBounds.width, minimum)
            let height = max(routeBounds.height, minimum)
            let rect = MKMapRect(
                x: routeBounds.midX - width / 2, y: routeBounds.midY - height / 2, width: width, height: height)
            // The animation of this fit is the app's own move, not the owner's.
            programmatic = true
            mapView.setVisibleMapRect(rect, edgePadding: padding, animated: animated)
            programmatic = false
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if overlay === self.overlay { return renderer }
            if overlay is MapVeilOverlay { return MapVeilRenderer(overlay: overlay) }
            return MKOverlayRenderer(overlay: overlay)
        }

        /// The scrubbed place is the map's only annotation.
        func mapView(_ mapView: MKMapView, viewFor annotation: any MKAnnotation) -> MKAnnotationView? {
            let view = mapView.dequeueReusableAnnotationView(withIdentifier: DayScrubMark.reuseIdentifier)
                ?? DayScrubMarkView(annotation: annotation, reuseIdentifier: DayScrubMark.reuseIdentifier)
            view.annotation = annotation
            return view
        }

        /// True while the coordinator itself moves the camera, so only the owner's pan, pinch or rotation counts.
        private var programmatic = false
        /// The owner's gesture started a change; a change MapKit makes on its own (a fit, a restore) has no gesture.
        private var gestureChange = false

        func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
            gestureChange = !programmatic && Self.gestureIsActive(on: mapView)
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            if gestureChange { plan.userMovedCamera() }
            gestureChange = false
            evaluate(on: mapView)
            scrubMark.update(on: mapView)
        }

        /// MapKit has no public "the user moved it" flag; its own gesture recognisers on the first subview tell.
        private static func gestureIsActive(on mapView: MKMapView) -> Bool {
            let recognisers = mapView.subviews.first?.gestureRecognizers ?? []
            return recognisers.contains { $0.state == .began || $0.state == .changed }
        }
    }
}
