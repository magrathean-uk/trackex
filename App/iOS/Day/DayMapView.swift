import MapKit
import SwiftUI
import Synchronization
import TrackexCore
import TrackexUI
import UIKit

/// The day as a full map: the muted dark, veiled `MKMapView` of the main map, fitted to the day's route
/// clear of the chrome, with the route drawn by `GlowRenderCore` in the day style, coloured by
/// speed and with every clip circle cut out. While Day details is open the route is fitted once above the
/// sheet's settled height, and the camera from before the sheet comes back when it closes.
struct DayMapView: UIViewRepresentable {
    let day: LocalDay
    let lines: [TrackLine]
    let clipCircles: [ZoneCircle]
    /// Space the floating chrome covers; the route is fitted inside the rest.
    let chromeInsets: UIEdgeInsets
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
            DayOverlayContent(day: day, lines: lines.filter { $0.coordinates.count >= 2 }, clipCircles: clipCircles),
            insets: chromeInsets, sheetHeight: sheetHeight, on: mapView)
    }

    static func dismantleUIView(_ mapView: MKMapView, coordinator: Coordinator) {
        mapView.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, MKMapViewDelegate {
        private let overlay = GlowOverlay()
        private lazy var renderer = DayOverlayRenderer(overlay: overlay, renderer: GlowRenderCore())
        private var routeBounds = MKMapRect.null
        private var fittedInsets: UIEdgeInsets?
        private var insets = UIEdgeInsets.zero
        /// The sheet height the route was last fitted above, and the camera to restore when the sheet closes.
        private var fittedSheetHeight: CGFloat?
        private var cameraBeforeSheet: MKMapCamera?
        var animated = true

        /// The smallest map height worth fitting the route into above the sheet.
        private static let minimumRouteRoom: CGFloat = 120

        func attach(to mapView: MKMapView) {
            // The delegate must be in place before the overlay is added, or MapKit caches an empty renderer.
            mapView.delegate = self
            MapVeilOverlay.install(on: mapView)  // under the route: added first at the same level
            mapView.addOverlay(overlay, level: .aboveRoads)
        }

        /// Swaps the drawn route when it changed, then fits it whenever the chrome insets change, once above
        /// a newly settled sheet, and back to the earlier camera when the sheet closes.
        func show(_ content: DayOverlayContent, insets: UIEdgeInsets, sheetHeight: CGFloat?, on mapView: MKMapView) {
            if renderer.show(content) {
                routeBounds = content.bounds
                fittedInsets = nil
            }
            self.insets = insets
            if let sheetHeight {
                fitAboveSheet(sheetHeight, on: mapView)
            } else {
                if let camera = cameraBeforeSheet {
                    mapView.setCamera(camera, animated: animated)
                    cameraBeforeSheet = nil
                }
                fittedSheetHeight = nil
                fitIfNeeded(on: mapView)
            }
        }

        private func fitAboveSheet(_ height: CGFloat, on mapView: MKMapView) {
            guard fittedSheetHeight != height, !routeBounds.isNull, mapView.bounds.width > 0 else { return }
            fittedSheetHeight = height
            if cameraBeforeSheet == nil { cameraBeforeSheet = mapView.camera.copy() as? MKMapCamera }
            var above = insets
            above.bottom = height + TTSpace.m
            // Too little map left above the sheet: leave the camera where it is.
            guard mapView.bounds.height - above.top - above.bottom >= Self.minimumRouteRoom else { return }
            fit(on: mapView, insets: above, animated: animated)
        }

        /// Fits the route once the view has a size, and again when the chrome resizes.
        private func fitIfNeeded(on mapView: MKMapView) {
            guard !routeBounds.isNull, mapView.bounds.width > 0, fittedInsets != insets else { return }
            let animate = fittedInsets != nil && animated
            fittedInsets = insets
            fit(on: mapView, insets: insets, animated: animate)
        }

        private func fit(on mapView: MKMapView, insets: UIEdgeInsets, animated: Bool) {
            // A single point or a short route still gets a readable neighbourhood around it.
            let minimum = MKMapPointsPerMeterAtLatitude(routeBounds.origin.coordinate.latitude) * 500
            let width = max(routeBounds.width, minimum)
            let height = max(routeBounds.height, minimum)
            let rect = MKMapRect(
                x: routeBounds.midX - width / 2, y: routeBounds.midY - height / 2, width: width, height: height)
            mapView.setVisibleMapRect(rect, edgePadding: insets, animated: animated)
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if overlay === self.overlay { return renderer }
            if overlay is MapVeilOverlay { return MapVeilRenderer(overlay: overlay) }
            return MKOverlayRenderer(overlay: overlay)
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            if fittedSheetHeight == nil { fitIfNeeded(on: mapView) }
        }
    }
}

/// What the day map draws: the day's lines and the clip circles.
struct DayOverlayContent: Sendable, Hashable {
    var day: LocalDay?
    var lines: [TrackLine]
    var clipCircles: [ZoneCircle]

    static let empty = DayOverlayContent(day: nil, lines: [], clipCircles: [])

    /// The map-point bounds of every line, or `MKMapRect.null` without lines.
    var bounds: MKMapRect {
        lines.flatMap(\.coordinates).reduce(MKMapRect.null) { rect, coordinate in
            let point = MKMapPoint(CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude))
            return rect.union(MKMapRect(origin: point, size: MKMapSize(width: 0, height: 0)))
        }
    }
}

/// Draws the day's route into the world-sized `GlowOverlay` with the day style.
final class DayOverlayRenderer: MKOverlayRenderer, @unchecked Sendable {
    // MapKit calls `draw` on background threads; the content is swapped under this lock.
    private let content = Mutex(DayOverlayContent.empty)
    private let renderer: any GlowRendering

    init(overlay: GlowOverlay, renderer: any GlowRendering) {
        self.renderer = renderer
        super.init(overlay: overlay)
    }

    /// Replaces what is drawn; true when it changed, after which every tile is redrawn.
    func show(_ next: DayOverlayContent) -> Bool {
        let changed = content.withLock { current in
            guard current != next else { return false }
            current = next
            return true
        }
        if changed { setNeedsDisplay() }
        return changed
    }

    override func draw(_ mapRect: MKMapRect, zoomScale: MKZoomScale, in context: CGContext) {
        let content = self.content.withLock { $0 }
        guard let day = content.day, !content.lines.isEmpty else { return }
        renderer.draw(
            [DayTrack(date: day, lines: content.lines)], in: context,
            projection: DayMapPointProjection(origin: overlay.boundingMapRect.origin),
            clipCircles: content.clipCircles,
            style: GlowStyle(
                lineWidth: TTRoute.dayLineWidth / zoomScale, baseAlpha: TTRoute.dayBaseAlpha, colourBySpeed: true))
    }
}

/// The overlay renderer's drawing space: MapKit map points relative to the overlay's origin, with
/// the clip scale of the main map's projection, so a clip circle is never drawn smaller than its zone.
struct DayMapPointProjection: GlowProjection {
    let origin: MKMapPoint

    func point(for coordinate: Coordinate) -> CGPoint {
        let point = MKMapPoint(CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude))
        return CGPoint(x: point.x - origin.x, y: point.y - origin.y)
    }

    func unitsPerMetre(at coordinate: Coordinate) -> CGFloat {
        let cosine = max(cos(coordinate.latitude * .pi / 180), 1e-6)
        return CGFloat(MKMapSize.world.width / (2 * .pi * Contract.earthRadiusMetres * cosine) * Self.clipSafety)
    }

    static let clipSafety = 1.0025
}
