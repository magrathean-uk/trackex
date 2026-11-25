import Foundation
import Testing
@testable import TrackexCore

/// `GET /v1/tiles/summary` (B3b): the small reply tile mode reads instead of the whole-history tracks.
@Suite struct RouteTileSummaryTests {
    @Test func aHubSummaryDecodesWithUnknownFieldsIgnored() throws {
        let body = Data("""
            {"revision":"0123456789abcdef0123456789abcdef","days":["2016-01-04","2026-06-14"],"vertices":1234567,\
            "bounds":{"west":18.9,"south":47.4,"east":19.2,"north":47.6},"later":true}
            """.utf8)
        let summary = try RouteTileSummary.decode(body)
        #expect(summary.revision == "0123456789abcdef0123456789abcdef")
        #expect(summary.days == [LocalDay("2016-01-04")!, LocalDay("2026-06-14")!])
        #expect(summary.vertices == 1_234_567)
        #expect(summary.bounds == .init(west: 18.9, south: 47.4, east: 19.2, north: 47.6))
    }

    @Test func anEmptyHubHasNoBounds() throws {
        let summary = try RouteTileSummary.decode(Data(#"{"revision":"r","days":[],"vertices":0,"bounds":null}"#.utf8))
        #expect(summary.days.isEmpty)
        #expect(summary.bounds == nil)
    }

    @Test func aMalformedSummaryIsRefused() {
        for body in [
            #"{"days":[],"vertices":0,"bounds":null}"#,
            #"{"revision":"r","days":["2026-13-01"],"vertices":0,"bounds":null}"#,
            #"{"revision":"r","days":[],"vertices":-1,"bounds":null}"#,
            #"{"revision":"r","days":[],"vertices":0,"bounds":{"west":10,"south":0,"east":5,"north":1}}"#,
            #"{"revision":"r","days":[],"vertices":0,"bounds":{"west":0,"south":-91,"east":5,"north":1}}"#,
            "not json"
        ] {
            #expect(throws: (any Error).self, "\(body)") { try RouteTileSummary.decode(Data(body.utf8)) }
        }
    }

    @Test func theSegmentBudgetMatchesTheHubsLowerCap() {
        // Review input (B3b): a saturated 65,536-segment city tile drew in about 300 ms on the Mac; the hub's
        // `MAX_SEGMENTS_PER_TILE` came down to a quarter so a dense tile draws in about 100 ms.
        #expect(RouteTilePayload.segmentBudget == 16_384)
    }
}
