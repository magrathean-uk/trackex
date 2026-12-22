#if os(iOS) || os(macOS)
import CoreGraphics
import Foundation
import MapKit
import SwiftUI
import Testing
import TrackexCore
@testable import TrackexUI

/// #307: the Day map's lines and the chart's reduced runs are prepared once per day, rules and width, and a
/// superseded preparation is never drawn for another.
@MainActor
@Suite struct DayPreparationTests {
    private let day = LocalDay("2026-11-13")!
    private let projection = MapPointProjection(origin: MKMapRect.world.origin)

    private func line(from east: Double, count: Int) -> TrackLine {
        let coordinates = (0..<count).map { Coordinate(latitude: 50 + Double($0) * 0.00002, longitude: east + Double($0) * 0.00003) }
        return TrackLine(coordinates: coordinates, source: .phone, meanSpeed: 5, visits: 1)
    }

    @Test func eachReadOfTheDayMakesANewPreparationBoundToItsRulesAndLines() async {
        let history = ChartsHistory(points: ChartsFixture.steady)
        let model = DayModel(day: day, history: history, deletions: ChartsDeletions(script: []))
        #expect(model.routeIndex.revision.day == nil, "nothing prepared before the day loads")
        await model.load()
        let first = model.routeIndex
        #expect(first.revision.day == day)
        #expect(first.matches(model.lines))
        await model.load()
        #expect(model.routeIndex !== first)
        #expect(model.routeIndex.revision != first.revision, "a read of the day or rules is a new revision")
    }

    @Test func aSupersededPreparationIsIgnoredForOtherLines() {
        let old = DayRouteIndex(revision: .init(day: day, rules: 1, generation: 1), lines: [line(from: 10, count: 3_000)])
        let other = [line(from: 11, count: 2_000)]
        #expect(old.matches([line(from: 10, count: 3_000)]))
        #expect(!old.matches(other), "other lines never use it")
        let a = DayOverlayContent(day: day, lines: [line(from: 10, count: 3_000)], clipCircles: [], index: old)
        let b = DayOverlayContent(day: day, lines: other, clipCircles: [], index: DayRouteIndex(
            revision: .init(day: day, rules: 2, generation: 2), lines: other))
        #expect(a != b)
        #expect(a == a)
    }

    @Test func drawingWithAStaleIndexEqualsDrawingWithoutOne() {
        let lines = [line(from: 10, count: 3_000)]
        let stale = DayRouteIndex(revision: .init(day: day, rules: 1, generation: 1), lines: [line(from: 12, count: 2_500)])
        let fresh = DayRouteIndex(revision: .init(day: day, rules: 1, generation: 2), lines: lines)
        func ink(_ index: DayRouteIndex?) -> [UInt8] {
            let size = 64
            var pixels = [UInt8](repeating: 0, count: size * size * 4)
            pixels.withUnsafeMutableBytes { raw in
                let context = CGContext(
                    data: raw.baseAddress, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                let centre = projection.point(for: lines[0].coordinates[1_500])
                let reach = CGFloat(300) * projection.unitsPerMetre(at: lines[0].coordinates[1_500])
                context.scaleBy(x: CGFloat(size) / (reach * 2), y: CGFloat(size) / (reach * 2))
                context.translateBy(x: -(centre.x - reach), y: -(centre.y - reach))
                GlowRenderCore(routeIndex: index).draw(
                    [DayTrack(date: day, lines: lines)], in: context, projection: projection, clipCircles: [],
                    style: GlowStyle(lineWidth: reach / 20, baseAlpha: 1))
            }
            return pixels
        }
        let plain = ink(nil)
        #expect(plain.contains { $0 != 0 }, "the line is in view")
        #expect(ink(stale) == plain, "a preparation of other lines is ignored")
        #expect(ink(fresh) == plain, "a matching preparation draws the same ink")
    }

    @Test func aRunIsReducedOncePerWidthAndEachModelKeepsItsOwnReduction() {
        func model(_ level: Double) -> TrackexSeriesCanvas.Model {
            let run = (0..<20_000).map { CGPoint(x: Double($0), y: level + sin(Double($0) / 50)) }
            return TrackexSeriesCanvas.Model(
                series: [TrackexSeriesCanvas.Series(id: "speed", runs: [run], role: .motion)], xDomain: 0...20_000,
                primaryDomain: 0...20, accessibilitySummary: "")
        }
        let a = model(5), b = model(9)
        func points(_ m: TrackexSeriesCanvas.Model, columns: Int) -> [CGPoint] {
            let run = m.series[0].runs[0]
            return m.reductions.reduced("speed", run: 0, columns: columns) {
                RunReduction.reduce(run, tags: nil as [Color]?, domain: m.xDomain, columns: columns)
            }.points
        }
        let first = points(a, columns: 300)
        #expect(first.count < 20_000)
        #expect(points(a, columns: 300) == first)
        #expect(a.reductions.buildCount == 1, "a second draw at the same width reuses it")
        _ = points(a, columns: 200)
        #expect(a.reductions.buildCount == 2, "a new width reduces again")
        #expect(points(b, columns: 300) != first, "another model never sees this model's reduction")
        #expect(b.reductions.buildCount == 1)
    }
}
#endif
