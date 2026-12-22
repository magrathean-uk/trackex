import CoreGraphics
import Foundation
import Testing
@testable import TrackexUI

/// #307: a dense plotted run is reduced to its width, keeping the first and last sample, the extrema in order and
/// colour changes, and never joining separate runs.
@Suite struct RunReductionTests {
    private let domain = 0.0...10_000.0

    private func dense(_ count: Int, _ value: (Int) -> Double) -> [CGPoint] {
        (0..<count).map { CGPoint(x: Double($0) * 10_000 / Double(count - 1), y: value($0)) }
    }

    @Test func aDenseRunIsReducedToItsWidthAndKeepsItsEnds() {
        let run = dense(100_000) { 5 + sin(Double($0) / 800) }
        let reduced = RunReduction.reduce(run, tags: nil as [Int]?, domain: domain, columns: 300)
        #expect(reduced.points.count <= 4 * 300 + 2)
        #expect(reduced.points.first == run.first && reduced.points.last == run.last)
        #expect(reduced.points.map(\.x) == reduced.points.map(\.x).sorted(), "order kept")
    }

    @Test func aShortPeakAZeroAndAColourChangeSurviveAtEveryWidth() {
        var run = dense(50_000) { _ in 10 }
        run[25_123].y = 41  // a one-sample peak
        run[30_001].y = 0  // a one-sample zero
        var tags = Array(repeating: 0, count: run.count - 1)
        for i in 40_000..<tags.count { tags[i] = 1 }  // the colour changes at sample 40,000
        for columns in [60, 120, 390, 1_000] {
            let reduced = RunReduction.reduce(run, tags: tags, domain: domain, columns: columns)
            #expect(reduced.points.contains(run[25_123]), "peak at \(columns) columns")
            #expect(reduced.points.contains(run[30_001]), "zero at \(columns) columns")
            #expect(reduced.points.contains(run[40_000]), "colour change at \(columns) columns")
            #expect(reduced.tags?.count == reduced.points.count - 1)
            // Each kept segment before the change is tag 0 and after it tag 1, as in the original.
            let changeAt = reduced.points.firstIndex(of: run[40_000])!
            #expect(reduced.tags![..<changeAt].allSatisfy { $0 == 0 } && reduced.tags![changeAt...].allSatisfy { $0 == 1 })
        }
    }

    @Test func aSparseRunIsLeftAlone() {
        let run = dense(200) { Double($0 % 7) }
        let reduced = RunReduction.reduce(run, tags: nil as [Int]?, domain: domain, columns: 300)
        #expect(reduced.points == run)
    }

    @Test func columnsFollowTheWidthAndCostLessThanTheFullRun() {
        #expect(RunReduction.columns(plotWidth: 320) == 320)
        let run = dense(200_000) { Double($0 % 97) }
        let clock = ContinuousClock()
        var kept = 0
        let time = clock.measure { kept = RunReduction.indices(of: run, tags: nil as [Int]?, domain: domain, columns: 390).count }
        print("run reduction bench: 200000 samples -> \(kept) drawn at 390 columns in \(time)")
        #expect(kept < 200_000 / 10)
    }
}
