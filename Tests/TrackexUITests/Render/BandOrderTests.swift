import CoreGraphics
import Foundation
import Testing
import TrackexCore
@testable import TrackexUI

/// B4 and M8: where routes overlap they keep their hue. Cores blend normally in band order (the faster band on
/// top), visits brighten a line only up to its band's colour, and only the halos add up, under a ceiling.
@Suite struct BandOrderTests {
    /// Flat projection: one drawing unit per metre east and north of (0, 0), y up as in a bitmap.
    private struct Flat: GlowProjection {
        static let metresPerDegree = Contract.earthRadiusMetres * .pi / 180
        func point(for c: Coordinate) -> CGPoint {
            CGPoint(x: 100 + c.longitude * Self.metresPerDegree, y: 100 + c.latitude * Self.metresPerDegree)
        }
        func unitsPerMetre(at coordinate: Coordinate) -> CGFloat { 1 }
    }

    private static let side = 200
    private let day = LocalDay(year: 2026, month: 1, day: 1)!

    private func canvas() -> CGContext {
        let context = CGContext(
            data: nil, width: Self.side, height: Self.side, bitsPerComponent: 8, bytesPerRow: Self.side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: Self.side, height: Self.side))
        return context
    }

    /// sRGB components 0...255 of the pixel at user-space (x, y), y up.
    private func pixel(_ context: CGContext, _ x: Int, _ y: Int) -> [Int] {
        let data = context.data!.assumingMemoryBound(to: UInt8.self)
        let index = (Self.side - 1 - y) * context.bytesPerRow + x * 4
        return [Int(data[index]), Int(data[index + 1]), Int(data[index + 2])]
    }

    private func components(_ colour: CGColor) -> [Int] {
        (colour.components ?? [0, 0, 0]).prefix(3).map { Int(($0 * 255).rounded()) }
    }

    private func distance(_ a: [Int], _ b: [Int]) -> Int { zip(a, b).map { abs($0 - $1) }.reduce(0, +) }

    private func line(_ from: (Double, Double), _ to: (Double, Double), speed: Double?, visits: Int = 1) -> TrackLine {
        let degrees = { (metres: Double) in metres / Flat.metresPerDegree }
        return TrackLine(
            coordinates: [Coordinate(latitude: degrees(from.1), longitude: degrees(from.0)),
                          Coordinate(latitude: degrees(to.1), longitude: degrees(to.0))],
            source: .phone, meanSpeed: speed, visits: visits)
    }

    @Test func theFasterBandIsDrawnOnTopWhateverTheInputOrder() {
        let walk = line((0, -60), (0, 60), speed: 1.4)  // band 0, vertical
        let drive = line((-60, 0), (60, 0), speed: 20)  // band 3, horizontal
        for lines in [[walk, drive], [drive, walk]] {
            let context = canvas()
            GlowRenderCore().draw(
                [DayTrack(date: day, lines: lines)], in: context, projection: Flat(), clipCircles: [],
                style: GlowStyle(lineWidth: 8, baseAlpha: 1))
            let centre = pixel(context, 100, 100)
            let driveColour = components(TrackexRoute.speedStops[3])
            let walkColour = components(TrackexRoute.speedStops[0])
            #expect(distance(centre, driveColour) < 12, "crossing \(centre) should be the drive colour \(driveColour)")
            #expect(distance(centre, driveColour) < distance(centre, walkColour))
        }
    }

    @Test func stackedVisitsOfOneBandNeverGoPastTheBandColour() {
        // The sample city's B4: forty runs along one street used to add up to white.
        let runs = (0..<40).map { _ in line((-60, 0), (60, 0), speed: 3.0) }
        let context = canvas()
        GlowRenderCore().draw(
            [DayTrack(date: day, lines: runs)], in: context, projection: Flat(), clipCircles: [],
            style: GlowStyle(lineWidth: 8, baseAlpha: TrackexRoute.allTimeBaseAlpha))
        let centre = pixel(context, 100, 100)
        let run = components(TrackexRoute.speedStops[1])
        for (drawn, band) in zip(centre, run) { #expect(drawn <= band + 2, "\(centre) brighter than \(run)") }
        #expect(distance(centre, run) < 12)
    }

    @Test func haloesAddUpOnlyToTheCeiling() {
        // Beside the cores only the halos are lit: many of them stay at or under the ceiling's grey.
        let lines = (0..<30).map { index in line((-60, Double(index % 3) - 1), (60, Double(index % 3) - 1), speed: Double(index % 5) * 6) }
        let context = canvas()
        GlowRenderCore().draw(
            [DayTrack(date: day, lines: lines)], in: context, projection: Flat(), clipCircles: [],
            style: GlowStyle(lineWidth: 4, baseAlpha: TrackexRoute.allTimeBaseAlpha), haloWidth: 16)
        let fringe = pixel(context, 100, 106)
        let ceiling = Int((TrackexRoute.haloCeiling * 255).rounded())
        for value in fringe { #expect(value <= ceiling + 2, "halo \(fringe) above the ceiling \(ceiling)") }
        #expect(fringe.max() ?? 0 > 0, "the halo is drawn")
    }

    @Test func noHaloWhenItsWidthIsZero() {
        let context = canvas()
        GlowRenderCore().draw(
            [DayTrack(date: day, lines: [line((-60, 0), (60, 0), speed: 20)])], in: context, projection: Flat(),
            clipCircles: [], style: GlowStyle(lineWidth: 4, baseAlpha: 1), haloWidth: 0)
        #expect(pixel(context, 100, 105) == [0, 0, 0])
        #expect(pixel(context, 100, 100) != [0, 0, 0])
    }

    @Test func visitBucketsAndTheirAlphas() {
        #expect([1, 2, 3, 4, 9, 10, 255].map(TrackexRoute.visitBucket) == [0, 1, 1, 2, 2, 3, 3])
        #expect(TrackexRoute.visitBucket(0) == 0)
        #expect(TrackexRoute.visitBucketAlphas.first == TrackexRoute.minimumCoreAlpha)
        #expect(TrackexRoute.visitBucketAlphas.last == 1)
        #expect(zip(TrackexRoute.visitBucketAlphas, TrackexRoute.visitBucketAlphas.dropFirst()).allSatisfy { $0 < $1 })
        // The day route keeps its own alpha for a single visit.
        #expect(TrackexRoute.coreAlpha(base: TrackexRoute.dayBaseAlpha, visits: 1) == TrackexRoute.dayBaseAlpha)
    }

    @Test func tileStrokesDrawUnknownThenSlowToFastAndDimToBright() {
        let strokes = [
            RouteTileStroke(band: 4, bucket: 0), RouteTileStroke(band: 0, bucket: 3), RouteTileStroke(band: nil, bucket: 2),
            RouteTileStroke(band: 0, bucket: 0), RouteTileStroke(band: 2, bucket: 1)
        ]
        #expect(strokes.sorted(by: RouteTileStroke.drawsBefore) == [
            RouteTileStroke(band: nil, bucket: 2), RouteTileStroke(band: 0, bucket: 0), RouteTileStroke(band: 0, bucket: 3),
            RouteTileStroke(band: 2, bucket: 1), RouteTileStroke(band: 4, bucket: 0)
        ])
    }
}
