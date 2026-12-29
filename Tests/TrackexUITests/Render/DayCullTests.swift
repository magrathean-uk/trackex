#if os(iOS) || os(macOS)
import CoreGraphics
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// #307: a long Day line is cut into chunks and only those reaching the draw area are projected.
@Suite struct DayCullTests {
    private let projection = MapPointProjection(origin: MKMapRect.world.origin)

    private func longLine(_ count: Int) -> [Coordinate] {
        (0..<count).map { Coordinate(latitude: 50 + Double($0) * 0.00002, longitude: 10 + Double($0) * 0.00003) }
    }

    private func rectAround(_ c: Coordinate, metres: Double) -> CGRect {
        let at = projection.point(for: c)
        let reach = CGFloat(metres) * projection.unitsPerMetre(at: c)
        return CGRect(x: at.x - reach, y: at.y - reach, width: reach * 2, height: reach * 2)
    }

    private struct Element: Equatable {
        var type: CGPathElementType
        var point: CGPoint
    }

    private func elements(_ path: CGPath) -> [Element] {
        var result: [Element] = []
        path.applyWithBlock { result.append(Element(type: $0.pointee.type, point: $0.pointee.points[0])) }
        return result
    }

    /// What the whole line draws in `view` with no thinning, worked out from every vertex without the code under test:
    /// each edge whose box reaches the view, with a move where the edge before it did not.
    private func uncropped(_ line: [Coordinate], within view: CGRect) -> [Element] {
        let points = line.map(projection.point(for:))
        var result: [Element] = []
        var drawing = false
        for (a, b) in zip(points, points.dropFirst()) {
            let reaches = max(a.x, b.x) >= view.minX && min(a.x, b.x) <= view.maxX
                && max(a.y, b.y) >= view.minY && min(a.y, b.y) <= view.maxY
            if reaches {
                if !drawing { result.append(Element(type: .moveToPoint, point: a)) }
                result.append(Element(type: .addLineToPoint, point: b))
            }
            drawing = reaches
        }
        return result
    }

    @Test func distantChunksAreNotProjectedAndTheDrawnPathIsTheSame() {
        let out = longLine(200_000)
        // Out and back again about 55 m to the north, so the view is left and entered once more.
        let half = Array(out.prefix(100_000))
        let thereAndBack = half + half.reversed().map { Coordinate(latitude: $0.latitude + 0.0005, longitude: $0.longitude) }
        for (line, centre, passes) in [(out, out[100_000], 1), (thereAndBack, half[50_000], 2)] {
            let view = rectAround(centre, metres: 200)
            let stretches = GlowRenderCore.visibleStretches(of: line, projection: projection, within: view)
            let projected = stretches.reduce(0) { $0 + $1.count }
            print("day cull bench: \(line.count) vertices, projected \(projected) (\(stretches.count) stretches)")
            #expect(projected < 2_000, "only the chunks near the view")
            let culled = CGMutablePath()
            for stretch in stretches {
                culled.addPath(GlowRenderCore.path(of: stretch.map(projection.point(for:)), within: view, minimumStep: 0))
            }
            let expected = uncropped(line, within: view)
            #expect(expected.filter { $0.type == .moveToPoint }.count == passes)
            let drawn = elements(culled)
            #expect(drawn.count == expected.count)
            #expect(drawn == expected, "the same segments in the same order, joined as before")
        }
    }

    @Test func aViewCoveringTheWholeLineKeepsOneStretchAndShortLinesAreWhole() {
        let line = longLine(5_000)
        let everything = CGRect(x: -1e12, y: -1e12, width: 2e12, height: 2e12)
        let stretches = GlowRenderCore.visibleStretches(of: line, projection: projection, within: everything)
        #expect(stretches.count == 1 && stretches[0].count == line.count)
        #expect(GlowRenderCore.visibleStretches(of: Array(line.prefix(100)), projection: projection, within: .zero).first?.count == 100)
        let far = rectAround(Coordinate(latitude: -40, longitude: 100), metres: 100)
        #expect(GlowRenderCore.visibleStretches(of: line, projection: projection, within: far).isEmpty)
    }
}
#endif
