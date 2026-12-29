import CoreGraphics
import Testing
@testable import TrackexUI

/// The path a tile strokes holds only what the tile shows: the stretches that reach it, with
/// vertices closer than the minimum step skipped. Without this a zoomed-out tile stroked every
/// vertex of a large history and took seconds, so the map showed no routes at that zoom.
@Suite("Glow path per tile")
struct GlowPathTests {
    private struct Elements {
        var moves = 0
        var lines = 0
        var points: [CGPoint] = []
    }

    private func elements(_ path: CGPath) -> Elements {
        var moves = 0, lines = 0
        var points: [CGPoint] = []
        path.applyWithBlock { element in
            switch element.pointee.type {
            case .moveToPoint:
                moves += 1
                points.append(element.pointee.points[0])
            case .addLineToPoint:
                lines += 1
                points.append(element.pointee.points[0])
            default: break
            }
        }
        return Elements(moves: moves, lines: lines, points: points)
    }

    /// A dense line along x from 0 to 10 000, one vertex per unit.
    private let dense = (0...10_000).map { CGPoint(x: CGFloat($0), y: 0) }

    @Test("Only the stretch that reaches the tile is added")
    func culls() {
        let path = GlowRenderCore.path(of: dense, within: CGRect(x: 4000, y: -10, width: 100, height: 20), minimumStep: 0)
        let result = elements(path)
        #expect(result.moves == 1)
        // The segments touching x 4000...4100, plus the one on each side that reaches the edge.
        #expect((100...103).contains(result.lines))
    }

    @Test("Vertices closer than the minimum step are skipped; the last vertex is kept")
    func thins() {
        let all = CGRect(x: -1, y: -1, width: 10_002, height: 2)
        let result = elements(GlowRenderCore.path(of: dense, within: all, minimumStep: 100))
        #expect(result.lines == 100)
        #expect(result.points.first == CGPoint(x: 0, y: 0))
        #expect(result.points.last == CGPoint(x: 10_000, y: 0))
        // An end one unit past the last step is closer than the minimum step and is still kept.
        let offStep = elements(GlowRenderCore.path(
            of: dense + [CGPoint(x: 10_001, y: 0)], within: all, minimumStep: 100))
        #expect(offStep.lines == 101)
        #expect(offStep.points.last == CGPoint(x: 10_001, y: 0))
    }

    @Test("A zoomed-out tile under a large history strokes a bounded number of vertices")
    func zoomedOutBudget() {
        // 4000 vertices wandering inside 30 drawing units, with a minimum step of 1: what a dense walk
        // is at country zoom. The path keeps a few dozen vertices, not thousands.
        var points: [CGPoint] = []
        for index in 0..<4000 {
            let angle = Double(index) * 0.01
            points.append(CGPoint(x: 15 + 15 * cos(angle), y: 15 + 15 * sin(angle * 0.7)))
        }
        let result = elements(GlowRenderCore.path(
            of: points, within: CGRect(x: 0, y: 0, width: 256, height: 256), minimumStep: 1))
        #expect(result.lines < 1000)
        #expect(result.lines > 10)
    }

    @Test("A segment crossing the tile with no vertex in it is kept; a line away from it is not")
    func crossingAndAway() {
        let tile = CGRect(x: 0, y: 0, width: 10, height: 10)
        let crossing = elements(GlowRenderCore.path(
            of: [CGPoint(x: -1000, y: 5), CGPoint(x: 1000, y: 5)], within: tile, minimumStep: 1))
        #expect(crossing.lines == 1)
        let away = GlowRenderCore.path(
            of: [CGPoint(x: -1000, y: 50), CGPoint(x: 1000, y: 50)], within: tile, minimumStep: 1)
        #expect(away.isEmpty)
    }

    @Test("Leaving and re-entering the tile starts a new stretch, so no line is drawn across the gap")
    func reentering() {
        let points = [
            CGPoint(x: 5, y: 5), CGPoint(x: 5, y: 500), CGPoint(x: 6, y: 500), CGPoint(x: 6, y: 5)
        ]
        let result = elements(GlowRenderCore.path(
            of: points, within: CGRect(x: 0, y: 0, width: 10, height: 10), minimumStep: 0.1))
        #expect(result.moves == 2)
        #expect(result.lines == 2)
    }
}
