import Foundation
import Testing
import TrackexCore
@testable import TrackexDiagnostics

@Suite struct JSONLinesDiagnosticsLogTests {
    let identity = BuildIdentity(device: .watch, buildNumber: "42", commit: "abc1234")

    func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trackex-diagnostics-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func lines(_ url: URL) throws -> [[String: Any]] {
        let text = try String(contentsOf: url, encoding: .utf8)
        return try text.split(separator: "\n").map { line in
            let object = try JSONSerialization.jsonObject(with: Data(line.utf8))
            return try #require(object as? [String: Any])
        }
    }

    func ids(_ objects: [[String: Any]]) -> [Int] {
        objects.compactMap { ($0["fields"] as? [String: Any])?["i"] as? Int }
    }

    /// R1-ALERTS round 3: Stop and exit's flush is bounded even when the writer is stalled on disk I/O.
    @Test func aBoundedFlushReturnsWhileTheWriterIsStalled() throws {
        let dir = try makeDirectory()
        let log = JSONLinesDiagnosticsLog(directory: dir, identity: identity)
        DiagnosticsFileWriter.shared(for: dir.standardizedFileURL).enqueue { _ in Thread.sleep(forTimeInterval: 1.5) }
        let start = Date()
        #expect(log.flush(within: .milliseconds(200)) == false)
        #expect(Date().timeIntervalSince(start) < 1)
        #expect(log.flush(within: .seconds(10)))
    }

    @Test func writesOneLineWithTheInterfaceKeys() throws {
        let dir = try makeDirectory()
        let log = JSONLinesDiagnosticsLog(directory: dir, identity: identity)
        let time = Date(timeIntervalSince1970: 1_781_420_400.25)
        log.record(DiagnosticsEvent(time: time, kind: .fix, fields: [
            "lat": .double(50.5), "speed": .double(.nan), "kept": .bool(true), "ts": .int64(1_781_420_400_250),
            "source": .string("gps \"quoted\"\n")
        ]))
        log.flush()
        let objects = try lines(dir.appendingPathComponent(JSONLinesDiagnosticsLog.currentFileName))
        #expect(objects.count == 1)
        let line = try #require(objects.first)
        #expect(Set(line.keys) == ["t", "device", "build", "commit", "kind", "fields"])
        #expect(line["t"] as? String == "2026-06-14T07:00:00.250Z")
        #expect(line["device"] as? String == "watch")
        #expect(line["build"] as? String == "42")
        #expect(line["commit"] as? String == "abc1234")
        #expect(line["kind"] as? String == "fix")
        let fields = try #require(line["fields"] as? [String: Any])
        #expect(fields["lat"] as? Double == 50.5)
        #expect(fields["speed"] is NSNull)
        #expect(fields["kept"] as? Bool == true)
        #expect(fields["ts"] as? Int == 1_781_420_400_250)
        #expect(fields["source"] as? String == "gps \"quoted\"\n")
    }

    @Test func writesEveryInterfaceKind() throws {
        let dir = try makeDirectory()
        let log = JSONLinesDiagnosticsLog(directory: dir, identity: identity)
        for kind in DiagnosticsKind.allCases { log.record(DiagnosticsEvent(kind: kind)) }
        log.flush()
        let kinds = try lines(dir.appendingPathComponent(JSONLinesDiagnosticsLog.currentFileName))
            .compactMap { $0["kind"] as? String }
        #expect(kinds == ["session", "fix", "transfer", "heartbeat", "launch", "wake", "zone", "alert", "rearm", "import"])
    }

    @Test func rotatesAtTheSizeCapAndDropsTheOldestFile() throws {
        let dir = try makeDirectory()
        let log = JSONLinesDiagnosticsLog(directory: dir, identity: identity, maxBytes: 1000, maxRotatedFiles: 2)
        for index in 0..<100 { log.record(DiagnosticsEvent(kind: .heartbeat, fields: ["i": .int(index)])) }
        log.flush()
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(names == ["diagnostics.1.jsonl", "diagnostics.2.jsonl", "diagnostics.jsonl"])
        var retained: [Int] = []
        for file in log.logFiles() {
            let size = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)
            #expect(size <= 1000)
            retained += ids(try lines(file))
        }
        // The newest lines survive in order with no gap; the oldest were dropped with the oldest file.
        #expect(retained.last == 99)
        #expect(retained.count < 100)
        #expect(retained == Array((100 - retained.count)..<100))
    }

    @Test func aSingleLineOverTheCapIsNotWrittenAndTheFilesStayWithinIt() throws {
        let dir = try makeDirectory()
        let log = JSONLinesDiagnosticsLog(directory: dir, identity: identity, maxBytes: 1000, maxRotatedFiles: 2)
        log.record(DiagnosticsEvent(kind: .heartbeat, fields: ["i": .int(1)]))
        log.record(DiagnosticsEvent(kind: .heartbeat, fields: ["i": .int(2), "big": .string(String(repeating: "x", count: 5000))]))
        log.record(DiagnosticsEvent(kind: .heartbeat, fields: ["i": .int(3)]))
        log.flush()
        var retained: [Int] = []
        for file in log.logFiles() {
            let size = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)
            #expect(size <= 1000, "\(file.lastPathComponent) is \(size) bytes")
            retained += ids(try lines(file))
        }
        #expect(retained.sorted() == [1, 3], "the oversized line is dropped and its neighbours kept")
    }

    @Test func reopenedLogCountsTheSizeAlreadyOnDisk() throws {
        let dir = try makeDirectory()
        do {
            let first = JSONLinesDiagnosticsLog(directory: dir, identity: identity, maxBytes: 600, maxRotatedFiles: 3)
            for index in 0..<3 { first.record(DiagnosticsEvent(kind: .launch, fields: ["i": .int(index)])) }
            first.flush()
            // Retire the shared writer so the reopened log gets a fresh one that must read the size from disk.
            first.stopWriting()
        }
        let second = JSONLinesDiagnosticsLog(directory: dir, identity: identity, maxBytes: 600, maxRotatedFiles: 3)
        for index in 3..<10 { second.record(DiagnosticsEvent(kind: .launch, fields: ["i": .int(index)])) }
        second.flush()
        var all: [Int] = []
        for file in second.logFiles() {
            let size = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)
            #expect(size <= 600)
            all += ids(try lines(file))
        }
        #expect(all == Array(0..<10))
    }

    @Test func concurrentWritersLoseAndInterleaveNothing() async throws {
        let dir = try makeDirectory()
        let logs = (0..<2).map { _ in
            JSONLinesDiagnosticsLog(directory: dir, identity: identity, maxBytes: 4096, maxRotatedFiles: 1000)
        }
        await withTaskGroup(of: Void.self) { group in
            for writer in 0..<8 {
                let log = logs[writer % 2]
                group.addTask {
                    for index in 0..<250 {
                        log.record(DiagnosticsEvent(kind: .transfer, fields: ["i": .int(writer * 250 + index)]))
                    }
                }
            }
        }
        let exported = try logs[0].exportFile(into: dir.appendingPathComponent("export"))
        let objects = try lines(exported)
        #expect(objects.count == 2000)
        #expect(ids(objects).sorted() == Array(0..<2000))
        #expect(logs[0].logFiles().count > 2)
    }

    @Test func exportsOneFileOldestFirst() throws {
        let dir = try makeDirectory()
        let log = JSONLinesDiagnosticsLog(directory: dir, identity: identity, maxBytes: 500, maxRotatedFiles: 5)
        for index in 0..<12 { log.record(DiagnosticsEvent(kind: .zone, fields: ["i": .int(index)])) }
        let exported = try log.exportFile(into: dir.appendingPathComponent("share"))
        #expect(exported.lastPathComponent == "trackex-diagnostics-watch-42-abc1234.jsonl")
        #expect(ids(try lines(exported)) == Array(0..<12))
        #expect(log.logFiles().count > 1)
    }

    @Test func recoversAnInterruptedFinalRecord() throws {
        let dir = try makeDirectory()
        let current = dir.appendingPathComponent(JSONLinesDiagnosticsLog.currentFileName)
        let previous = DiagnosticsEvent(kind: .launch, fields: ["i": .int(1)])
        let partial = Data(("{\"fields\":{\"partial\":\"" + String(repeating: "x", count: 8192)).utf8)
        try (DiagnosticsLine.encode(previous, identity: identity) + partial).write(to: current)

        let log = JSONLinesDiagnosticsLog(directory: dir, identity: identity)
        let share = dir.appendingPathComponent("share")
        let firstExport = try log.exportFile(into: share)
        #expect((try? ids(lines(firstExport))) == [1])

        log.record(DiagnosticsEvent(kind: .launch, fields: ["i": .int(2)]))
        let secondExport = try log.exportFile(into: share)
        #expect((try? ids(lines(secondExport))) == [1, 2])
        #expect((try? ids(lines(current))) == [1, 2])
    }
}
