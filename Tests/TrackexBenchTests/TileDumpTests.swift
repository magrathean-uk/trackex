import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient

/// The dump checks of `BenchSettings`, on synthetic pages.
@Suite struct TileDumpTests {
    // Cursors as the hub writes them (hub/src/api/history.rs, `cursor_for`), worked out apart from the Swift check:
    // hex of the day, then 16 hex digits of SHA-256 over "tracks|all||<level>\n<day>".
    private let after1 = "323032362d30312d3031.4625ab5948913035"

    private func page(_ days: [Int], cursor: String?, level: Int = 3) -> String {
        let features = days.map { day in
            """
            {"type":"Feature","geometry":{"type":"MultiLineString","coordinates":[[[-20,-40],[-20.001,-40.001]]]},\
            "properties":{"date":"2026-01-0\(day)","lines":[{"source":"phone","mean_speed_mps":1.4,"visits":1}]}}
            """
        }.joined(separator: ",")
        // Spaced as another JSON writer would: the check reads the decoded value, not the text.
        let next = cursor.map { "\"\($0)\"" } ?? "null"
        return """
            {"type":"FeatureCollection","period":"all","at":null,"level": \(level),"features":[\(features)],"cursor" : \(next)}
            """
    }
}
