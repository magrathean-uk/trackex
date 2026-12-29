import Foundation
import Testing
import TrackexCore
@testable import TrackexHubClient

/// The dump checks of `BenchSettings`, on synthetic pages.
@Suite struct TileDumpTests {
    // Cursors as the hub writes them (hub/src/api/history.rs, `cursor_for`), worked out apart from the Swift check:
    // hex of the day, then 16 hex digits of SHA-256 over "tracks|all||<level>\n<day>".
    private let after1 = "323032362d30312d3031.4625ab5948913035"
    private let after2 = "323032362d30312d3032.eb843b4ebfa08359"
    private let after4 = "323032362d30312d3034.083c06597403d34e"
    private let after2AtLevel2 = "323032362d30312d3032.a5cd3746952d731a"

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

    private var clean: [Int: String] {
        [0: page([1, 2], cursor: after2), 1: page([3, 4], cursor: after4), 2: page([5], cursor: nil)]
    }

    private func withDump(_ pages: [Int: String], _ body: (BenchSettings) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("trackex-dump-\(UUID().uuidString)")
        let dump = root.appendingPathComponent("10")
        try FileManager.default.createDirectory(at: dump, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for (index, text) in pages {
            try Data(text.utf8).write(to: dump.appendingPathComponent("tracks-L3-p\(index).json"))
        }
        let settings = try #require(BenchSettings(
            ["TRACKEX_V11_DIR": root.path, "TRACKEX_V11_SIZE": "10", "TRACKEX_V11_LEVEL": "3"]))
        try body(settings)
    }

    private func refused(_ pages: [Int: String], sourceLocation: SourceLocation = #_sourceLocation) throws {
        try withDump(pages) { settings in
            #expect(throws: BenchSettings.IncompleteDump.self, sourceLocation: sourceLocation) { try settings.pageURLs() }
        }
    }

    @Test func aCleanDumpIsReadOnceInOrder() throws {
        try withDump(clean) { settings in
            var days: [LocalDay] = []
            var reads = 0
            let urls = try settings.readPages { data in
                reads += 1
                let page = try HubWire.tracksPage(data)
                days += page.days.map(\.date)
                return page
            }
            #expect(urls.count == 3)
            #expect(reads == 3)
            #expect(days == (1...5).map { LocalDay(year: 2026, month: 1, day: $0)! })
            let listed = try settings.pageURLs()
            #expect(listed == urls)
        }
    }

    @Test func aStaleTailIsRefused() throws {
        // A shorter new dump written over a longer one: its final page is followed by an old one.
        try refused([0: page([1, 2], cursor: after2), 1: page([3, 4], cursor: nil), 2: page([5], cursor: nil)])
        // An old page that does not follow the cursor before it.
        try refused([0: page([1, 2], cursor: after2), 1: page([2, 4], cursor: after4), 2: page([5], cursor: nil)])
    }

    @Test func aMissingMiddlePageIsRefused() throws {
        var pages = clean
        pages[1] = nil
        try refused(pages)
    }

    @Test func aCursorOfAnotherLevelOrPositionIsRefused() throws {
        var pages = clean
        pages[0] = page([1, 2], cursor: after2AtLevel2)
        try refused(pages)
        pages[0] = page([1, 2], cursor: after2, level: 2)
        try refused(pages)
        pages[0] = page([1, 2], cursor: after1)
        try refused(pages)
        pages[0] = page([1, 2], cursor: "not-a-cursor")
        try refused(pages)
    }

    @Test func anIncompleteDumpIsRefused() throws {
        try refused([0: page([1, 2], cursor: after2), 1: page([3, 4], cursor: after4)])
    }
}
