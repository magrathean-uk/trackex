#if os(macOS)
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

@Suite("Glow overlay spatial index")
struct GlowIndexTests {
    private func line(_ coordinates: [(Double, Double)]) -> TrackLine {
        TrackLine(
            coordinates: coordinates.map { Coordinate(latitude: $0.0, longitude: $0.1) }, source: .phone,
            meanSpeed: 1.4, visits: 1)
    }

    private func rect(latitude: Double, longitude: Double, metres: Double) -> MKMapRect {
        let centre = MKMapPoint(CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
        let size = metres * MKMapPointsPerMeterAtLatitude(latitude)
        return MKMapRect(x: centre.x - size / 2, y: centre.y - size / 2, width: size, height: size)
    }

    private func content(lines: [TrackLine]) -> GlowOverlayContent {
        let day = LocalDay(year: 2026, month: 1, day: 1)!
        return GlowOverlayContent(days: [DayTrack(date: day, lines: lines)], clipCircles: [], revision: 1)
    }

    @Test("A far-away tile looks at none of many separate routes")
    func farTileSkipsEntries() {
        // 400 short routes a kilometre apart along a parallel, then a tile far to the east.
        let lines = (0..<400).map { line([(51, Double($0) * 0.015), (51.001, Double($0) * 0.015 + 0.001)]) }
        let content = content(lines: lines)
        let far = rect(latitude: 51, longitude: 40, metres: 500)
        #expect(content.candidates(for: far).isEmpty)
        #expect(content.tracks(intersecting: far).isEmpty)
        let near = rect(latitude: 51, longitude: 0.015 * 100, metres: 300)
        #expect(content.candidates(for: near).count < lines.count / 10)
        #expect(content.tracks(intersecting: near).count >= 1)
    }

    @Test("A line crossing a tile with no vertex inside is still returned, in content order")
    func crossingLine() {
        let crossing = line([(51, -0.05), (51, 0.05)])
        let other = line([(51.0005, 0), (51.0006, 0.0001)])
        let content = content(lines: [crossing, other, line([(52, 0), (52.001, 0.001)])])
        let tile = rect(latitude: 51, longitude: 0, metres: 400)
        #expect(content.tracks(intersecting: tile).map(\.lines[0]) == [crossing, other])
    }
}
#endif
