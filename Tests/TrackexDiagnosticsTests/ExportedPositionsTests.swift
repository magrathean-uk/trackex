import Foundation
import Testing
import TrackexCore
@testable import TrackexDiagnostics

/// What the share sheet gets: the file `exportFile` writes, not only the function that strips a line.
@Suite struct ExportedPositionsTests {
    @Test func theExportedFileHoldsNoPositionAndKeepsTheRest() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trackex-export-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = JSONLinesDiagnosticsLog(
            directory: directory, identity: BuildIdentity(device: .phone, buildNumber: "42", commit: "abc1234"))
        log.record(DiagnosticsEvent(kind: .fix, fields: [
            "lat": .double(50.123456), "lon": .double(10.654321), "speed": .double(1.75), "accuracy": .double(5)
        ]))
        log.record(DiagnosticsEvent(kind: .session, fields: [
            "event": .string("outing_start"), "phone_lat": .double(50.123456), "phone_lon": .double(10.654321),
            "zone_radius_m": .double(173.25), "distance_m": .double(987.5)
        ]))

        let exported = try log.exportFile(into: directory.appendingPathComponent("share"))
        let text = try String(contentsOf: exported, encoding: .utf8)
        #expect(text.split(separator: "\n").count == 2, "every line is still there")
        for gone in ["lat", "lon", "zone_", "distance_m", "50.123456", "10.654321", "173.25", "987.5"] {
            #expect(!text.contains(gone), "the export still holds \(gone)")
        }
        #expect(text.contains("\"speed\":1.75"))
        #expect(text.contains("\"accuracy\":5"))
        #expect(text.contains("outing_start"))
    }

    /// The strip goes by field names, so a position logged under a name it does not know would be shared. This reads
    /// the app's own sources: a field whose value is written from a coordinate, a distance or a radius must have a
    /// name `LogStripping` takes out.
    @Test func everyFieldWrittenFromAPositionHasANameTheExportDrops() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        // A field and its value, up to the next field on the line.
        let field = #/"([a-z0-9_]+)"\]?\s*[:=]\s*\.(?:double|string|int|int64)\(((?:(?!"[a-z0-9_]+"\]?\s*[:=]\s*\.).)*)/#
        let position = #/latitude|longitude|[cC]oordinate|[dD]istance|radiusMetres/#
        var found: Set<String> = []
        for folder in ["Sources", "App"] {
            let files = try #require(FileManager.default.enumerator(
                at: root.appending(path: folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                for match in try String(contentsOf: file, encoding: .utf8).matches(of: field)
                where match.output.2.contains(position) {
                    let name = String(match.output.1)
                    found.insert(name)
                    #expect(LogStripping.isLocation(name), "\(file.lastPathComponent) logs a position as \(name)")
                }
            }
        }
        #expect(found.isSuperset(of: ["distance_m", "radius_m"]), "the search still finds the fields there are")
    }
}
