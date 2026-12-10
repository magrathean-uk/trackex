import CoreGraphics
import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// APP-06: a line cut at a deleted area's rim, drawn after the area's zone is removed (so the live clip circles no
/// longer hold it), lights no pixel inside the area: no round cap and no halo past the cut.
@Suite("Purge rim caps")
struct PurgeRimCapTests {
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

    /// Pixels lit strictly inside the area after drawing `lines` with no live clip circles.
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
                guard (dx * dx + dy * dy).squareRoot() < area.radiusMetres - 0.5 else { continue }
                if data[(size - 1 - y) * context.bytesPerRow + x * 4 + 3] > 0 { lit += 1 }
            }
        }
        return lit
    }

    @Test("A pending line cut at a purged rim lights nothing inside once its zone is removed")
    @MainActor func pendingLayer() {
        // Oblique, so a square end would poke in too; the pending layer cuts it as `MapModel` does.
        let line = TrackLine(
            coordinates: [projection.coordinate(-400, -120), projection.coordinate(400, 100)],
            source: .phone, meanSpeed: 3, visits: 1)
        let purged = PurgedArea(circle: area, deletedAt: Date(), confirmedAt: nil)
        let pending = MapModel.clipPending([DayTrack(date: LocalDay(year: 2026, month: 5, day: 1)!, lines: [line])], to: [purged])
        let lines = pending.flatMap(\.lines)
        #expect(lines.count == 2)
        #expect(litInside(lines) == 0)
        #expect(litInside([line]) > 0, "the uncut line does cross the area")
    }

    @Test("A Day route scrubbed at a deleted area lights nothing inside it")
    func dayRenderer() {
        let deletedAt = Date(timeIntervalSince1970: 2_000_000_000)
        let start = deletedAt.addingTimeInterval(-3600)
        // A detour into the area that returns to the same side: both surviving ends lie west of it.
        var metres: [(Double, Double)] = stride(from: -400.0, through: -10, by: 10).map { ($0, -40) }
        metres += stride(from: -10.0, through: -400, by: -10).map { ($0, 40) }
        let points = metres.enumerated().map { index, m in
            let c = projection.coordinate(m.0, m.1)
            return Point(
                timestamp: start.addingTimeInterval(Double(index) * 5), utcOffsetMinutes: 0, latitude: c.latitude,
                longitude: c.longitude, altitude: nil, horizontalAccuracy: 5, speed: 2, course: -1, source: .phone)
        }
        let purged = PurgedArea(circle: area, deletedAt: deletedAt, confirmedAt: nil)
        let lines = DayRoute.lines(of: PurgedArea.scrub(points, areas: [purged]), areas: [purged])
        #expect(!lines.isEmpty)
        #expect(litInside(lines) == 0)
    }
}
