import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import TrackexUI

/// #193: what the chart draws of each run at a width. Only a dense run is reduced, once a width; a sparse or stepped
/// run is drawn whole and never reaches the cache.
@Suite("Chart drawn runs")
struct ChartDrawnRunTests {
    private typealias Canvas = TrackexSeriesCanvas

    private func run(from start: Double, count: Int, span: Double) -> [CGPoint] {
        (0..<count).map { CGPoint(x: start + span * Double($0) / Double(count - 1), y: 5 + sin(Double($0) / 9)) }
    }

    /// Two colours, changing halfway along the run.
    private func colours(_ run: [CGPoint]) -> [Color] {
        (0..<(run.count - 1)).map { $0 < run.count / 2 ? .speedRamp0 : .speedRamp1 }
    }

    private func model(_ runs: [[CGPoint]], coloured: Bool = true, stepped: Bool = false) -> Canvas.Model {
        let series = Canvas.Series(
            id: "speed", runs: runs, role: .motion, isStepped: stepped, segmentColours: coloured ? runs.map(colours) : nil)
        return Canvas.Model(series: [series], xDomain: 0...10_000, primaryDomain: 0...10, accessibilitySummary: "")
    }

    private func draw(_ model: Canvas.Model, columns: Int) -> [ReducedRunCache.Reduced] {
        let series = model.series[0]
        return series.runs.indices.map { model.drawnRun($0, of: series, columns: columns) }
    }

    @Test("Many short runs are drawn whole, in their colours, and never reduced")
    func sparseRunsBypassTheCache() {
        let runs = (0..<1_024).map { run(from: Double($0) * 9, count: 2 + $0 % 5, span: 8) }
        let model = model(runs)
        for columns in [320, 300, 390, 320] {
            let drawn = draw(model, columns: columns)
            #expect(drawn.map(\.points) == runs)
            #expect(drawn.map(\.tags) == runs.map(colours))
        }
        #expect(model.reductions.buildCount == 0)
    }

    @Test("A stepped series keeps every sample, however dense")
    func steppedRunsAreWhole() {
        let dense = run(from: 0, count: 20_000, span: 10_000)
        let model = model([dense], stepped: true)
        let drawn = draw(model, columns: 300)[0]
        #expect(drawn.points == dense)
        #expect(drawn.tags == colours(dense))
        #expect(model.reductions.buildCount == 0)
    }

    @Test("Dense runs are reduced once a width, and coming back to a width reduces them again")
    func denseRunsAreReducedOncePerWidth() {
        let runs = [
            run(from: 0, count: 8_000, span: 4_000), run(from: 4_500, count: 6, span: 100), run(from: 5_000, count: 9_000, span: 5_000)
        ]
        let model = model(runs)
        for (columns, builds) in [(300, 2), (300, 2), (200, 4), (200, 4), (300, 6)] {
            let drawn = draw(model, columns: columns)
            #expect(model.reductions.buildCount == builds, "after a draw at \(columns)")
            for (index, run) in runs.enumerated() {
                let expected = RunReduction.reduce(run, tags: colours(run), domain: model.xDomain, columns: columns)
                #expect(drawn[index].points == expected.points)
                #expect(drawn[index].tags == expected.tags)
            }
            #expect(drawn[0].points.count < runs[0].count && drawn[2].points.count < runs[2].count)
        }
    }

    @Test("The cache starts at more than four samples a column, where the reduction does")
    func theLimitIsTheReductions() {
        let atLimit = run(from: 0, count: 1_200, span: 10_000), above = run(from: 0, count: 1_201, span: 10_000)
        #expect(RunReduction.reduce(atLimit, tags: colours(atLimit), domain: 0...10_000, columns: 300).points == atLimit)
        let model = model([atLimit, above])
        _ = draw(model, columns: 300)
        #expect(model.reductions.buildCount == 1)
    }

    @Test("Colours that do not fit their run are left out")
    func unfitColoursAreLeftOut() {
        let points = run(from: 0, count: 10, span: 100)
        let series = Canvas.Series(id: "speed", runs: [points, points], role: .motion, segmentColours: [[.speedRamp0]])
        let model = Canvas.Model(series: [series], xDomain: 0...100, primaryDomain: 0...10, accessibilitySummary: "")
        #expect(draw(model, columns: 300).allSatisfy { $0.tags == nil && $0.points == points })
        #expect(draw(self.model([points], coloured: false), columns: 300)[0].tags == nil)
    }
}
