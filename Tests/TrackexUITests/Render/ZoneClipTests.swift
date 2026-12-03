import CoreGraphics
import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// Equirectangular test projection around (51, 0); user space has y up, as in a bitmap context.
private struct TestProjection: GlowProjection {
    let scale: CGFloat  // drawing units per metre
    let origin = Coordinate(latitude: 51, longitude: 0)
    static let metresPerDegree = Contract.earthRadiusMetres * .pi / 180

    func point(for c: Coordinate) -> CGPoint {
        let x = (c.longitude - origin.longitude) * Self.metresPerDegree * cos(origin.latitude * .pi / 180)
        let y = (c.latitude - origin.latitude) * Self.metresPerDegree
        return CGPoint(x: 500 + x * scale, y: 500 + y * scale)
    }
    func unitsPerMetre(at coordinate: Coordinate) -> CGFloat { scale }

    func coordinate(eastMetres x: Double, northMetres y: Double) -> Coordinate {
        Coordinate(
            latitude: origin.latitude + y / Self.metresPerDegree,
            longitude: origin.longitude + x / (Self.metresPerDegree * cos(origin.latitude * .pi / 180)))
    }
}

private struct Canvas {
    static let size = 1000
    let context: CGContext
    init() {
        context = CGContext(
            data: nil, width: Self.size, height: Self.size, bitsPerComponent: 8, bytesPerRow: Self.size * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: Self.size, height: Self.size))
    }
    /// Sum of r+g+b at a user-space pixel (x right, y up).
    func level(x: Int, y: Int) -> Int {
        let data = context.data!.assumingMemoryBound(to: UInt8.self)
        let row = Self.size - 1 - y
        let i = row * context.bytesPerRow + x * 4
        return Int(data[i]) + Int(data[i + 1]) + Int(data[i + 2])
    }
    func litPixels(inside circle: (centre: CGPoint, radius: CGFloat), margin: CGFloat) -> Int {
        var count = 0
        for y in 0..<Self.size {
            for x in 0..<Self.size {
                let dx = CGFloat(x) + 0.5 - circle.centre.x
                let dy = CGFloat(y) + 0.5 - circle.centre.y
                if (dx * dx + dy * dy).squareRoot() < circle.radius - margin, level(x: x, y: y) > 0 { count += 1 }
            }
        }
        return count
    }
    func totalLit() -> Int {
        var n = 0
        for y in 0..<Self.size { for x in 0..<Self.size where level(x: x, y: y) > 0 { n += 1 } }
        return n
    }
}

private let testDay = LocalDay(year: 2026, month: 1, day: 1)!
private let style = GlowStyle(lineWidth: 6, baseAlpha: 0.5)
private let projection = TestProjection(scale: 1)  // 1 unit per metre, 1000 m canvas

private func line(_ metres: [(Double, Double)], speed: Double? = nil, visits: Int = 1) -> TrackLine {
    TrackLine(
        coordinates: metres.map { projection.coordinate(eastMetres: $0.0, northMetres: $0.1) },
        source: .phone, meanSpeed: speed, visits: visits)
}

/// Keeps every `stride`th vertex plus the last, as a simplification level would.
private func simplified(_ points: [(Double, Double)], level: Int) -> [(Double, Double)] {
    let stride = [1, 2, 4, 8][level]
    var out = points.enumerated().filter { $0.offset % stride == 0 }.map(\.element)
    if let last = points.last, out.last! != last { out.append(last) }
    return out
}

private func dense(_ from: (Double, Double), _ to: (Double, Double), steps: Int = 64) -> [(Double, Double)] {
    (0...steps).map { i in
        let t = Double(i) / Double(steps)
        return (from.0 + (to.0 - from.0) * t, from.1 + (to.1 - from.1) * t)
    }
}

@Suite struct ZoneClipTests {
    private let circles = [
        ZoneCircle(centre: projection.coordinate(eastMetres: 0, northMetres: 0), radiusMetres: 100),
        ZoneCircle(centre: projection.coordinate(eastMetres: 120, northMetres: 0), radiusMetres: 60),  // overlaps the first
        ZoneCircle(centre: projection.coordinate(eastMetres: -250, northMetres: 200), radiusMetres: 70)  // deleted area
    ]

    private func fixtureLines(level: Int) -> [TrackLine] {
        let crossing = dense((-400, 0), (400, 0))  // through both overlapping circles
        let skirting = dense((-400, 130), (400, 130))  // passes just outside the first circle
        let chording = dense((-350, 200), (-150, 200))  // chord across the deleted area, off-centre
        let diagonal = dense((-400, -400), (400, 400))  // through the first circle's centre
        return [crossing, skirting, chording, diagonal].map { line(simplified($0, level: level)) }
    }

    @Test(arguments: 0...3) func noLitPixelInsideAnyCircle(level: Int) {
        let canvas = Canvas()
        GlowRenderCore().draw(
            [DayTrack(date: testDay, lines: fixtureLines(level: level))],
            in: canvas.context, projection: projection, clipCircles: circles, style: style)
        #expect(canvas.totalLit() > 1000, "the fixture must light pixels outside the circles")
        for circle in circles {
            let c = projection.point(for: circle.centre)
            // One pixel inside the rim: anti-aliased coverage at the rim pixel itself is allowed.
            #expect(canvas.litPixels(inside: (c, CGFloat(circle.radiusMetres)), margin: 1.5) == 0)
        }
    }

    @Test func withoutCirclesTheCircleInteriorIsLit() {
        let canvas = Canvas()
        GlowRenderCore().draw(
            [DayTrack(date: testDay, lines: fixtureLines(level: 0))],
            in: canvas.context, projection: projection, clipCircles: [], style: style)
        let c = projection.point(for: circles[0].centre)
        #expect(canvas.litPixels(inside: (c, 100), margin: 1.5) > 0)
    }

    @Test func brightnessGrowsWithVisitsAndOverlap() {
        func centreLevel(visits: Int, lines: Int) -> Int {
            let canvas = Canvas()
            let l = line([(-300, 0), (300, 0)], visits: visits)
            GlowRenderCore().draw(
                [DayTrack(date: testDay, lines: Array(repeating: l, count: lines))],
                in: canvas.context, projection: projection, clipCircles: [], style: style)
            return canvas.level(x: 500, y: 500)
        }
        let one = centreLevel(visits: 1, lines: 1)
        #expect(centreLevel(visits: 3, lines: 1) > one)
        #expect(centreLevel(visits: 1, lines: 2) > one)
    }

    @Test func twoSegmentsAreNeverJoined() {
        let canvas = Canvas()
        let a = line([(-300, 0), (-100, 0)])
        let b = line([(100, 0), (300, 0)])
        GlowRenderCore().draw(
            [DayTrack(date: testDay, lines: [a, b])],
            in: canvas.context, projection: projection, clipCircles: [], style: style)
        #expect(canvas.level(x: 500, y: 500) == 0)
        #expect(canvas.level(x: 300, y: 500) > 0)
        #expect(canvas.level(x: 700, y: 500) > 0)
    }

    @Test func speedColourIsTheBandOfFiveFixedBands() {
        func kmh(_ value: Double) -> Double { value / 3.6 }
        // Walk below 7 km/h, run 7 to 15, cycle 15 to 35, drive 35 to 90, fast 90 and over; an edge
        // belongs to the faster band.
        let cases: [(Double, SpeedBand)] = [
            (0, .walk), (kmh(6.99), .walk), (kmh(7), .run), (kmh(14.99), .run), (kmh(15), .cycle),
            (kmh(34.99), .cycle), (kmh(35), .drive), (kmh(89.99), .drive), (kmh(90), .fast), (kmh(300), .fast)
        ]
        for (speed, band) in cases {
            #expect(TrackexRoute.band(for: speed) == band, "\(speed * 3.6) km/h")
            #expect(TrackexRoute.speedColour(speed) == TrackexRoute.speedStops[band.rawValue])
        }
        // Walking (1.4 m/s), running (3), cycling (5.5), 50 km/h and 130 km/h each get their own colour.
        let colours = [1.4, 3, 5.5, kmh(50), kmh(130)].map(TrackexRoute.speedColour)
        #expect(Set(colours.map { $0.components ?? [] }).count == 5)
        // Missing, negative and non-finite speeds have no band.
        for speed in [nil, -1, -0.001, .nan, .infinity] as [Double?] {
            #expect(TrackexRoute.band(for: speed) == nil)
            #expect(TrackexRoute.speedColour(speed) == TrackexRoute.glow)
        }
    }

    @Test func dayRouteSplitsAtTheBandEdges() {
        // 6 and 8 km/h fell on one ramp stop under the old scale; they are walk and run now.
        let a = ChartsFixture.point(0)
        #expect(DayRoute.speedBand(from: a, to: ChartsFixture.point(60, east: 100)) == .walk)
        #expect(DayRoute.speedBand(from: a, to: ChartsFixture.point(60, east: 134)) == .run)
        #expect(DayRoute.speedBand(from: a, to: ChartsFixture.point(60, east: 400)) == .cycle)
    }

    @Test func unknownSpeedFallsBackToTheGlowColour() {
        let unknown = line([(0, 0), (10, 0)], speed: nil)
        #expect(GlowRenderCore.colour(for: unknown) == TrackexRoute.glow)
        #expect(GlowRenderCore.colour(for: line([(0, 0), (10, 0)], speed: -1)) == TrackexRoute.glow)
    }

    /// Build 13: speed colour is the only mode; a known speed never draws in the plain glow colour.
    @Test func knownSpeedAlwaysDrawsTheSpeedColour() {
        #expect(GlowRenderCore.colour(for: line([(0, 0), (10, 0)], speed: 36)) == TrackexRoute.speedColour(36))
        func pixel(speed: Double) -> Int {
            let canvas = Canvas()
            GlowRenderCore().draw(
                [DayTrack(date: testDay, lines: [line([(-300, 0), (300, 0)], speed: speed)])],
                in: canvas.context, projection: projection, clipCircles: [], style: style)
            let data = canvas.context.data!.assumingMemoryBound(to: UInt8.self)
            let i = (Canvas.size - 1 - 500) * canvas.context.bytesPerRow + 500 * 4
            return Int(data[i]) - Int(data[i + 2])  // red minus blue
        }
        #expect(pixel(speed: 36) > 0)
        #expect(pixel(speed: 0) < 0)
    }
}
