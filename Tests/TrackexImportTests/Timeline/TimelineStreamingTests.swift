import Foundation
import Testing
@testable import TrackexImport

@Suite struct TimelineStreamingTests {
    /// A Takeout `Records.json` of at least `bytes` bytes, written in 4 MiB pieces; returns the record count.
    private func writeRecords(to url: URL, bytes: Int) throws -> Int {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        try out.write(contentsOf: Data(#"{"locations":["#.utf8))
        let padding = String(repeating: "x", count: 380)
        var written = 0
        var count = 0
        var piece = Data()
        while written + piece.count < bytes {
            let seconds = count % 60
            let minutes = (count / 60) % 60
            let hours = (count / 3600) % 24
            let day = 1 + (count / 86_400) % 28
            let lat = 100_000_000 + (count % 10_000) * 10
            let record = #"""
                \#(count == 0 ? "" : ","){"latitudeE7":\#(lat),"longitudeE7":-300000000,"accuracy":15,"velocity":2,\#
                "heading":45,"altitude":3,"source":"WIFI","deviceTag":-1,"platformType":"ANDROID",\#
                "formFactor":"PHONE","serverTimestamp":"2026-03-01T00:00:00Z","activity":[{"activity":[\#
                {"type":"STILL","confidence":"\#(padding)"}],"timestamp":"2026-03-01T12:00:00Z"}],\#
                "timestamp":"2026-03-\#(String(format: "%02d", day))T\#(String(format: "%02d:%02d:%02d", hours, minutes, seconds))Z"}
                """#
            piece.append(contentsOf: record.utf8)
            count += 1
            if piece.count >= 4 << 20 {
                try out.write(contentsOf: piece)
                written += piece.count
                piece.removeAll(keepingCapacity: true)
            }
        }
        piece.append(contentsOf: "]}".utf8)
        try out.write(contentsOf: piece)
        return count
    }

    @Test func memoryStaysFlatOnA500MBFile() async throws {
        let dir = try TempDirectory()
        let url = dir.url.appendingPathComponent("Records.json")
        let target = 500 << 20
        let count = try autoreleasepool { try writeRecords(to: url, bytes: target) }
        let size = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        #expect(size >= target)

        let sink = CountingSink()
        let baseline = CountingSink.footprint()
        let report = try await TimelineImporter(sink: sink).importFile(at: url)
        #expect(report.pointsRead == count)
        #expect(sink.points == count)
        #expect(report.unknownEntries == 0)
        let growth = Int64(sink.peakFootprint) - Int64(baseline)
        // The file is 500 MB; reading it whole would add at least that. Allow generous slack for the allocator.
        #expect(growth < 100 << 20, "footprint grew by \(growth >> 20) MiB")
    }
}
