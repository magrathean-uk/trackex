#if os(iOS) || os(macOS)
import Foundation
import MapKit
import Testing
import TrackexCore
@testable import TrackexUI

/// #299: coverage at the draw limits is deterministic and bounded, and stand-in ink stays in its footprint.
@Suite struct TileBudgetTests {
    @Test func theSegmentBudgetIsSharedSoNoTileIsStarved() {
        // Within the budget everything is drawn.
        #expect(RouteTileGeometry.shares(counts: [10, 20, 30], budget: 100) == [10, 20, 30])
        // Beyond it a dense tile early in the order no longer takes everything: small tiles keep all, the rest share.
        let counts = [120_000, 5_000, 120_000, 40_000]
        let shares = RouteTileGeometry.shares(counts: counts, budget: RouteTileGeometry.maxSegmentsPerDraw)
        #expect(shares.reduce(0, +) <= RouteTileGeometry.maxSegmentsPerDraw)
        #expect(shares[1] == 5_000, "a small tile is whole")
        #expect(shares[0] > 38_000 && shares[2] > 38_000 && shares[3] > 38_000, "the dense ones share what is left")
        #expect(abs(shares[0] - shares[2]) <= 1 && abs(shares[0] - shares[3]) <= 1)
        // Repeated calls match.
        #expect(shares == RouteTileGeometry.shares(counts: counts, budget: RouteTileGeometry.maxSegmentsPerDraw))
        // Many dense tiles: each still gets something.
        let many = RouteTileGeometry.shares(counts: Array(repeating: 50_000, count: 64), budget: 120_000)
        #expect(many.allSatisfy { $0 > 0 } && many.reduce(0, +) <= 120_000)
    }

    @Test func aDrawOverMoreThan64KeysFallsBackToACoarserZoomNotNothing() {
        let span = RouteTileGeometry.tileSpan(zoom: 14)
        let wide = MKMapRect(x: 100 * span, y: 100 * span, width: 20 * span, height: 20 * span)  // 441 tiles at z14
        #expect(RouteTileGeometry.keys(in: wide, zoom: 14).isEmpty, "the strict query still refuses")
        let keys = RouteTileGeometry.coveringKeys(in: wide, zoom: 14)
        #expect(!keys.isEmpty && keys.count <= RouteTileGeometry.maxTilesPerDraw)
        #expect(keys.allSatisfy { $0.z < 14 })
        let fine = MKMapRect(x: 100 * span, y: 100 * span, width: 2 * span, height: 2 * span)
        #expect(RouteTileGeometry.coveringKeys(in: fine, zoom: 14) == RouteTileGeometry.keys(in: fine, zoom: 14))
    }

    private func tile(_ key: RouteTileKey, saturated: Bool) -> RouteTile {
        var data = Data()
        let count = saturated ? RouteTilePayload.segmentBudget : 1
        for _ in 0..<count {
            for v in [10, 10, 40, 40] { withUnsafeBytes(of: Int16(v).littleEndian) { data.append(contentsOf: $0) } }
            withUnsafeBytes(of: UInt16(0).littleEndian) { data.append(contentsOf: $0) }
            data.append(contentsOf: [1, 0])
        }
        return RouteTile(key: key, segments: data, days: [LocalDay("2026-06-14")!], stride: 12)
    }

    @Test func aSaturatedTilesAncestorIsClippedToThatTilesFootprint() {
        let saturated = RouteTileKey(z: 14, x: 8_000, y: 5_000)!
        let sibling = RouteTileKey(z: 14, x: 8_001, y: 5_000)!
        let home = saturated.ancestor(levels: 2)!
        let cache = [
            saturated: tile(saturated, saturated: true), sibling: tile(sibling, saturated: false),
            home: tile(home, saturated: false)
        ]
        let plan = RouteTileHitTest.plan([saturated, sibling], from: { cache[$0] })
        let stand = plan.first { $0.tile.key == home }
        #expect(stand?.clips == [saturated], "the z12 ancestor inks only the saturated tile's own area")
        #expect(plan.first { $0.tile.key == sibling }?.clips == nil, "the detailed sibling is drawn whole")
        // Two saturated tiles under one ancestor: both footprints, once.
        let other = RouteTileKey(z: 14, x: 8_001, y: 5_001)!
        var both = cache
        both[other] = tile(other, saturated: true)
        let plan2 = RouteTileHitTest.plan([saturated, other], from: { both[$0] })
        #expect(plan2.count == 1 && plan2[0].clips == [saturated, other])
    }
}
#endif
