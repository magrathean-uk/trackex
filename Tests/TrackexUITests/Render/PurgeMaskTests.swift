import CoreGraphics
import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// APP-06, general rule: a line older than a deleted area that comes within halo reach of its circle is drawn with
/// the circle masked out, whether or not clipping changed its geometry; a route recorded after the deletion is not.
@Suite("Purge masks near the rim")
struct PurgeMaskTests {
    private struct Projection: GlowProjection {
        let origin = Coordinate(latitude: 51, longitude: 0)
        static let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

        func point(for c: Coordinate) -> CGPoint {
            let x = (c.longitude - origin.longitude) * Self.metresPerDegree * cos(origin.latitude * .pi / 180)
            let y = (c.latitude - origin.latitude) * Self.metresPerDegree
            return CGPoint(x: 500 + x, y: 500 + y)
        }
        func unitsPerMetre(at coordinate: Coordinate) -> CGFloat { 1 }

        func coordinate(_ x: Double, _ y: Double) -> Coordinate {
            Coordinate(
                latitude: origin.latitude + y / Self.metresPerDegree,
                longitude: origin.longitude + x / (Self.metresPerDegree * cos(origin.latitude * .pi / 180)))
        }
    }

    private let projection = Projection()
    private var area: ZoneCircle { ZoneCircle(centre: projection.coordinate(0, 0), radiusMetres: 150) }
    private let style = GlowStyle(lineWidth: 12, baseAlpha: 0.8)

    /// Pixels lit wholly inside the area after drawing `lines` with no live clip circles.
    private func litInside(_ lines: [TrackLine]) -> Int {
        let size = 1000
        let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        GlowRenderCore().draw(
            [DayTrack(date: LocalDay(year: 2026, month: 5, day: 1)!, lines: lines)], in: context,
            projection: projection, clipCircles: [], style: style)
        let data = context.data!.assumingMemoryBound(to: UInt8.self)
        var lit = 0
        for y in 0..<size {
            for x in 0..<size {
                let dx = Double(x) + 0.5 - 500, dy = Double(y) + 0.5 - 500
                // Whole pixels only: one the rim crosses may be lit by its part outside (half a diagonal, 0.71).
                guard (dx * dx + dy * dy).squareRoot() < area.radiusMetres - 0.75 else { continue }
                if data[(size - 1 - y) * context.bytesPerRow + x * 4 + 3] > 0 { lit += 1 }
            }
        }
        return lit
    }

    private let oldDay = LocalDay(year: 2026, month: 5, day: 1)!
    private var deletedAt: Date { Date(timeIntervalSince1970: 1_800_000_000) }
    private var purged: PurgedArea { PurgedArea(circle: area, deletedAt: deletedAt, confirmedAt: nil) }

    private func history(_ line: TrackLine, on day: LocalDay) -> [TrackLine] {
        PurgedArea.clip([DayTrack(date: day, lines: [line])], fetchedAt: deletedAt.addingTimeInterval(-60), areas: [purged])
            .flatMap(\.lines)
    }

    @Test("An older line passing 1 m outside the rim lights nothing inside")
    @MainActor func outsideTheRim() {
        let line = TrackLine(
            coordinates: [projection.coordinate(-400, 151), projection.coordinate(400, 151)],
            source: .phone, meanSpeed: 3, visits: 1)
        #expect(litInside([line]) > 0, "unmasked, its core and halo reach inside")
        #expect(litInside(history(line, on: oldDay)) == 0)
        let pending = MapModel.clipPending([DayTrack(date: oldDay, lines: [line])], to: [purged]).flatMap(\.lines)
        #expect(litInside(pending) == 0)
    }

    @Test("A cached piece ending on the rim with no cut flags lights nothing inside")
    func cachedRimPiece() {
        let line = TrackLine(
            coordinates: [projection.coordinate(-400, -60), projection.coordinate(-138.4, -58.5)],
            source: .phone, meanSpeed: 3, visits: 1)
        #expect(litInside([line]) > 0, "its round cap reaches inside")
        #expect(litInside(history(line, on: oldDay)) == 0)
    }

    @Test("A Day route passing just outside the rim lights nothing inside")
    func dayRoute() {
        let start = deletedAt.addingTimeInterval(-3600)
        let points = stride(from: -400.0, through: 400, by: 10).enumerated().map { index, x in
            let c = projection.coordinate(x, 151)
            return Point(
                timestamp: start.addingTimeInterval(Double(index) * 5), utcOffsetMinutes: 0, latitude: c.latitude,
                longitude: c.longitude, altitude: nil, horizontalAccuracy: 5, speed: 2, course: -1, source: .phone)
        }
        #expect(litInside(DayRoute.lines(of: points)) > 0)
        let lines = DayRoute.lines(of: PurgedArea.scrub(points, areas: [purged]), areas: [purged])
        #expect(litInside(lines) == 0)
    }

    @Test("A route recorded after the deletion is drawn whole")
    func laterRoute() {
        let line = TrackLine(
            coordinates: [projection.coordinate(-400, 0), projection.coordinate(400, 0)],
            source: .phone, meanSpeed: 3, visits: 1)
        let later = PurgedArea.latestDay(of: deletedAt.addingTimeInterval(3 * 86400))
        let drawn = history(line, on: later)
        #expect(drawn == [line])
        #expect(drawn.allSatisfy { $0.cutAt.isEmpty })
        #expect(litInside(drawn) == litInside([line]))
        #expect(litInside(drawn) > 0)
    }
}
