#if os(iOS) || os(macOS)
import CoreGraphics
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// A8: one start and one end mark per trip on the Day map, never near a zone (principle 4).
@Suite struct DayTripMarksTests {
    private func line(_ points: [(Double, Double)]) -> TrackLine {
        TrackLine(coordinates: points.map { Coordinate(latitude: $0.0, longitude: $0.1) }, source: .phone, meanSpeed: 1, visits: 1)
    }

    @Test func stretchesThatMeetAreOneTrip() {
        // A walk cut into speed stretches, then a drive that starts elsewhere.
        let lines = [
            line([(51, 0), (51.001, 0)]), line([(51.001, 0), (51.002, 0)]), line([(51.002, 0), (51.003, 0.001)]),
            line([(52, 1), (52.01, 1)])
        ]
        #expect(DayTripMarks.trips(lines) == [
            .init(start: .init(latitude: 51, longitude: 0), end: .init(latitude: 51.003, longitude: 0.001)),
            .init(start: .init(latitude: 52, longitude: 1), end: .init(latitude: 52.01, longitude: 1))
        ])
        #expect(DayTripMarks.trips([]).isEmpty)
        #expect(DayTripMarks.trips([line([(51, 0)])]).isEmpty)
    }

    @Test func noMarkInsideOrAtTheEdgeOfAZone() {
        let projection = MapPointProjection(origin: MKMapPoint(x: 0, y: 0))
        let home = Coordinate(latitude: 51.5, longitude: -0.1)
        let zone = ZoneCircle(centre: home, radiusMetres: 200)
        let radius: CGFloat = 4.5 / CGFloat(pow(2.0, 16 - 20))  // 4.5 pt at MapKit zoom 16
        let inside = projection.point(for: home)
        #expect(!DayTripMarks.clear(inside, radius: radius, of: [zone], projection: projection))
        // Just outside the circle a mark would still reach into it.
        let edge = projection.point(for: Coordinate(latitude: home.latitude + 210 / 111_195, longitude: home.longitude))
        #expect(!DayTripMarks.clear(edge, radius: radius, of: [zone], projection: projection))
        let away = projection.point(for: Coordinate(latitude: home.latitude + 0.02, longitude: home.longitude))
        #expect(DayTripMarks.clear(away, radius: radius, of: [zone], projection: projection))
        #expect(DayTripMarks.clear(inside, radius: radius, of: [], projection: projection))
    }

    @Test func aTripFromHomeDrawsOnlyItsEndMark() throws {
        // Drawn: the pixels around the start inside the zone stay dark; the end mark lights its square.
        let projection = MapPointProjection(origin: MKMapPoint(x: 0, y: 0))
        let home = Coordinate(latitude: 51.5, longitude: -0.1)
        let away = Coordinate(latitude: 51.5, longitude: -0.09)
        let a = projection.point(for: home), b = projection.point(for: away)
        let side = 400
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let span = Double(b.x - a.x) * 2
        let scale = CGFloat(Double(side) / span)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -(a.x - CGFloat(span) / 4), y: -(a.y - CGFloat(span) / 2))
        let radius = 6 / scale
        DayTripMarks.draw(
            [.init(start: home, end: away)], in: context, projection: projection,
            clipCircles: [ZoneCircle(centre: home, radiusMetres: 150)], radius: radius)
        let data = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        func alpha(at point: CGPoint) -> UInt8 {
            let device = point.applying(context.ctm)
            let x = Int(device.x), y = side - 1 - Int(device.y)
            return data[y * context.bytesPerRow + x * 4 + 3]
        }
        #expect(alpha(at: a) == 0, "no start mark inside the zone")
        #expect(alpha(at: b) > 0, "the end mark is drawn")
    }
}
#endif
