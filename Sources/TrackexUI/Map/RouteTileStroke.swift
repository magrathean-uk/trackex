import CoreGraphics

/// One stroke of a route tile draw: a speed band (nil: the glow colour) and the visit bucket of its segments'
/// weights (`TrackexRoute.visitBucket`), which sets its core alpha.
struct RouteTileStroke: Hashable {
    var band: Int?
    var bucket: Int

    /// The core alpha of the bucket (`TrackexRoute.visitBucketAlphas`).
    var alpha: CGFloat { TrackexRoute.visitBucketAlphas[min(max(0, bucket), TrackexRoute.visitBucketAlphas.count - 1)] }

    /// Draw order (B4, M8): unknown speed, then the bands slow to fast, within a band the dimmer bucket first.
    static func drawsBefore(_ a: RouteTileStroke, _ b: RouteTileStroke) -> Bool {
        let rankA = a.band.map { $0 + 1 } ?? 0, rankB = b.band.map { $0 + 1 } ?? 0
        return rankA != rankB ? rankA < rankB : a.bucket < b.bucket
    }
}
