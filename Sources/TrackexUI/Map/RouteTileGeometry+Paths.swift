// Source: teslatlas-service (app/Tesatlas/Features/Trips/TesatlasVectorRouteOverlay.swift), AGPL-3.0-only.
// strokeTile (segments culled in tile pixels and mapped to drawing space from two corners), moved here from
// RouteTileOverlay.swift.
#if os(iOS) || os(macOS)
import MapKit
import TrackexCore

extension RouteTileGeometry {
    /// As `path` (with `mapRect` already padded), split by stroke (speed band and visits, from the payload v2
    /// speed bin and weight) when
    /// `byBand`; band nil is no speed, drawn in the glow colour. At most `budget` segments are added, and
    /// `budget` is reduced by those added. A segment whose newest day is in `hiding` is drawn with one visit fewer,
    /// or not at all when that day's was its only one (`drawnVisits`). Every segment is its own two-point subpath,
    /// and each stroke's segments come in paths of at most `maxSegmentsPerPath`, stroked one by one.
    static func paths(
        of tile: RouteTile, within mapRect: MKMapRect, origin: MKMapPoint, byBand: Bool, budget: inout Int,
        hiding: Set<LocalDay> = []
    ) -> [RouteTileStroke: [CGMutablePath]] {
        var paths: [RouteTileStroke: [CGMutablePath]] = [:]
        var filled: [RouteTileStroke: Int] = [:]
        let perPath = max(1, maxSegmentsPerPath)
        let count = tile.segmentCount
        guard count > 0, budget > 0 else { return paths }
        let split = byBand && tile.hasDetail
        let span = tileSpan(zoom: tile.key.z)
        let perPixel = span / tilePixels
        let tileX = Double(tile.key.x) * span
        let tileY = Double(tile.key.y) * span
        let minPx = ((mapRect.minX - tileX) / perPixel).rounded(.down)
        let maxPx = ((mapRect.maxX - tileX) / perPixel).rounded(.up)
        let minPy = ((mapRect.minY - tileY) / perPixel).rounded(.down)
        let maxPy = ((mapRect.maxY - tileY) / perPixel).rounded(.up)
        let offsetX = tileX - origin.x
        let offsetY = tileY - origin.y
        for index in 0..<count {
            let s = tile.segment(index)
            let x1 = Double(s.x1), y1 = Double(s.y1), x2 = Double(s.x2), y2 = Double(s.y2)
            if max(x1, x2) < minPx || min(x1, x2) > maxPx || max(y1, y2) < minPy || min(y1, y2) > maxPy { continue }
            guard let visits = drawnVisits(of: tile, index, hiding: hiding) else { continue }
            let stroke = split
                ? RouteTileStroke(band: band(ofBin: tile.speedBin(index)), bucket: TrackexRoute.visitBucket(visits))
                : RouteTileStroke(band: nil, bucket: 0)
            let used = filled[stroke, default: 0]
            if used % perPath == 0 { paths[stroke, default: []].append(CGMutablePath()) }
            filled[stroke] = used + 1
            guard let path = paths[stroke]?.last else { continue }
            path.move(to: CGPoint(x: offsetX + x1 * perPixel, y: offsetY + y1 * perPixel))
            path.addLine(to: CGPoint(x: offsetX + x2 * perPixel, y: offsetY + y2 * perPixel))
            budget -= 1
            if budget <= 0 { break }
        }
        return paths
    }

    /// The visits a segment is drawn with, nil when it is not drawn. The hub merges the same segment of every day into
    /// one that carries the newest day alone. When that day is in `hiding`, something else strokes its line, so its
    /// visit is taken off; the visits of earlier days exist only here and stay.
    static func drawnVisits(of tile: RouteTile, _ index: Int, hiding: Set<LocalDay>) -> Int? {
        let weight = tile.weight(index)
        guard !hiding.isEmpty, let day = tile.day(index), hiding.contains(day) else { return weight }
        return weight > 1 ? weight - 1 : nil
    }

    /// How many segments `paths` would add for `mapRect` without a budget: the segments whose pixel box meets it,
    /// less those only `hiding` days drew. The same test as `paths`, so a share is counted on what is drawn.
    static func segmentCount(of tile: RouteTile, within mapRect: MKMapRect, hiding: Set<LocalDay> = []) -> Int {
        let span = tileSpan(zoom: tile.key.z)
        let perPixel = span / tilePixels
        let minPx = ((mapRect.minX - Double(tile.key.x) * span) / perPixel).rounded(.down)
        let maxPx = ((mapRect.maxX - Double(tile.key.x) * span) / perPixel).rounded(.up)
        let minPy = ((mapRect.minY - Double(tile.key.y) * span) / perPixel).rounded(.down)
        let maxPy = ((mapRect.maxY - Double(tile.key.y) * span) / perPixel).rounded(.up)
        var count = 0
        for index in 0..<tile.segmentCount {
            let s = tile.segment(index)
            let x1 = Double(s.x1), y1 = Double(s.y1), x2 = Double(s.x2), y2 = Double(s.y2)
            if max(x1, x2) < minPx || min(x1, x2) > maxPx || max(y1, y2) < minPy || min(y1, y2) > maxPy { continue }
            if drawnVisits(of: tile, index, hiding: hiding) == nil { continue }
            count += 1
        }
        return count
    }
}
#endif
