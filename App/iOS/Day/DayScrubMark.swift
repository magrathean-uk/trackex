import MapKit
import SwiftUI
import TrackexCore
import TrackexUI
import UIKit

/// The Day map with the place of the moment read on the speed chart. Only this view reads that place, so a moving
/// finger updates the map and not the whole screen around it.
struct DayScrubbedMap: View {
    let model: DayModel
    let chromeInsets: UIEdgeInsets
    let sheetHeight: CGFloat?
    let animated: Bool

    var body: some View {
        DayMapView(
            day: model.day, lines: model.lines, clipCircles: model.clipCircles, marks: model.tripMarks,
            routeIndex: model.routeIndex, chromeInsets: chromeInsets, scrubPlace: model.scrubPlace,
            sheetHeight: sheetHeight, animated: animated)
    }
}

/// Keeps one mark at the scrubbed place: an annotation, so moving it does not draw the route again. It is there only
/// while all of it keeps clear of every zone and deleted area at the current zoom.
@MainActor
final class DayScrubMark {
    static let reuseIdentifier = "day.scrub"

    private let annotation = MKPointAnnotation()
    private var place: DayScrubPlace?
    private var isShown = false

    func show(_ place: DayScrubPlace?, on mapView: MKMapView) {
        self.place = place
        update(on: mapView)
    }

    /// Also called when the map's region changed: what the mark covers on the ground follows the zoom.
    func update(on mapView: MKMapView) {
        guard let place, let scale = MapScreenScale.mapPointsPerPoint(of: mapView),
              place.isClear(radius: Double(DayScrubMarkView.radius) * scale) else {
            if isShown { mapView.removeAnnotation(annotation) }
            isShown = false
            return
        }
        annotation.coordinate = CLLocationCoordinate2D(
            latitude: place.coordinate.latitude, longitude: place.coordinate.longitude)
        if !isShown { mapView.addAnnotation(annotation) }
        isShown = true
    }
}

/// A filled near-white disc with a dark edge, larger than the trip marks (an open ring and a square), so shape and
/// size tell it apart. Decoration for a finger on the chart: VoiceOver has the chart's summary.
final class DayScrubMarkView: MKAnnotationView {
    /// The mark's half size on screen, its edge included.
    static let radius: CGFloat = TrackexRoute.tripMarkRadius * 1.6

    override init(annotation: (any MKAnnotation)?, reuseIdentifier: String?) {
        super.init(annotation: annotation, reuseIdentifier: reuseIdentifier)
        let side = Self.radius * 2
        frame = CGRect(x: 0, y: 0, width: side, height: side)
        layer.cornerRadius = Self.radius
        layer.backgroundColor = TrackexRoute.tripMark
        layer.borderColor = TrackexRoute.tripMarkEdge
        layer.borderWidth = 2
        displayPriority = .required
        isEnabled = false
        canShowCallout = false
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}
