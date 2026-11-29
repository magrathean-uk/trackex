import MapKit
import TrackexCore
import TrackexHistory

/// Routes the sample's trips with Apple Maps, the same maps the app draws on, so the lines sit on its streets.
/// One directions request per stretch between waypoints, in order; the lines are kept in memory only
/// (`DemoRouteBook`), never stored. Any failure throws and the trip keeps its baked line.
struct MapKitDemoRouteResolver: DemoRouteResolving {
    struct NoRoute: Error {}

    func route(through waypoints: [Coordinate], travel: DemoRoute.Travel) async throws -> [Coordinate] {
        var line: [Coordinate] = []
        for (from, to) in zip(waypoints, waypoints.dropFirst()) {
            // Past the book's budget no further request goes out.
            try Task.checkCancellation()
            let request = MKDirections.Request()
            request.source = Self.item(from)
            request.destination = Self.item(to)
            request.transportType = switch travel {
            case .walking: .walking
            case .cycling: .cycling
            case .driving: .automobile
            }
            request.requestsAlternateRoutes = false
            let response = try await MKDirections(request: request).calculate()
            guard let polyline = response.routes.first?.polyline, polyline.pointCount >= 2 else { throw NoRoute() }
            var points = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: polyline.pointCount)
            polyline.getCoordinates(&points, range: NSRange(location: 0, length: polyline.pointCount))
            // Filled per polyline, before the join, so a gap between two stretches is still judged as it is.
            line += DemoRoute.filledIn(points.map { Coordinate(latitude: $0.latitude, longitude: $0.longitude) })
        }
        return line
    }

    private static func item(_ coordinate: Coordinate) -> MKMapItem {
        MKMapItem(location: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude), address: nil)
    }
}
