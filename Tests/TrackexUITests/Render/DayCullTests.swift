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

    @Test func distantChunksAreNotProjectedAndTheDrawnPathIsTheSame() {
        let line = longLine(200_000)
        let view = rectAround(line[100_000], metres: 200)
        let stretches = GlowRenderCore.visibleStretches(of: line, projection: projection, within: view)
        let projected = stretches.reduce(0) { $0 + $1.count }
        print("day cull bench: 200000 vertices, projected \(projected) (\(stretches.count) stretches)")
        #expect(projected < 2_000, "only the chunks near the view")
        let culled = CGMutablePath()
        for stretch in stretches {
            culled.addPath(GlowRenderCore.path(of: stretch.map(projection.point(for:)), within: view, minimumStep: 0))
        }
        let whole = GlowRenderCore.path(of: line.map(projection.point(for:)), within: view, minimumStep: 0)
        #expect(culled.boundingBoxOfPath == whole.boundingBoxOfPath)
        #expect(!culled.isEmpty)
        var cullCount = 0, wholeCount = 0
        culled.applyWithBlock { _ in cullCount += 1 }
        whole.applyWithBlock { _ in wholeCount += 1 }
        #expect(cullCount == wholeCount, "the same segments, joined as before")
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
