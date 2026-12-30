import Foundation
import Testing
import TrackexDiagnostics
import TrackexWatchSync

@Suite(.timeLimit(.minutes(1))) struct WatchLogRequestsTests {
    @Test func timeoutFailsThenANewRequestCanSucceed() async throws {
        let requests = WatchLogRequests()
        let (sent, input) = AsyncStream<String>.makeStream()
        var ids = sent.makeAsyncIterator()
        await #expect(throws: WatchLogRequests.Failure.timedOut) {
            _ = try await requests.request(timeout: .milliseconds(1)) { input.yield($0) }
        }
        let expired = try #require(await ids.next())
        let file = URL(fileURLWithPath: "/watch-logs/retry.jsonl")
        let retry = try await requests.request { id in
            #expect(id != expired)
            Task {
                await requests.complete(id: expired, result: .success(URL(fileURLWithPath: "/old.jsonl")))
                await requests.complete(id: id, result: .success(file))
            }
        }
        #expect(retry == file)
        input.finish()
    }

    @Test func unavailableSendAndFailedSaveFailVisiblyAndAllowRetry() async throws {
        let requests = WatchLogRequests()
        await #expect(throws: WatchLogRequests.Failure.unavailable) {
            _ = try await requests.request { _ in throw WatchLogRequests.Failure.unavailable }
        }
        await #expect(throws: ScriptedFailure.self) {
            _ = try await requests.request { id in
                Task { await requests.complete(id: id, result: .failure(ScriptedFailure())) }
            }
        }
        let file = URL(fileURLWithPath: "/watch-logs/saved.jsonl")
        #expect(try await requests.request { id in
            Task { await requests.complete(id: id, result: .success(file)) }
        } == file)
    }

    @Test func cancellationReleasesTheWaitingExport() async throws {
        let requests = WatchLogRequests()
        let (sent, input) = AsyncStream<String>.makeStream()
        var ids = sent.makeAsyncIterator()
        let export = Task { try await requests.request { input.yield($0) } }
        let id = try #require(await ids.next())
        export.cancel()
        await #expect(throws: CancellationError.self) { try await export.value }
        await requests.complete(id: id, result: .success(URL(fileURLWithPath: "/late.jsonl")))
        input.finish()
    }

    @Test func onlyTheNewestReceivedWatchLogIsKept() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let older = directory.appendingPathComponent("older.jsonl")
        let newest = directory.appendingPathComponent("newest.jsonl")
        try Data().write(to: older)
        try Data().write(to: newest)
        LogExport.keepOnly(newest, in: directory)
        let left = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        #expect(left.map(\.lastPathComponent) == ["newest.jsonl"])
    }

    @Test func watchRequestRetriesFailedTransferAndCleansSnapshot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString
        let parsed = try #require(WatchLogMessage.requestID(in: [WatchLogMessage.requestKey: id]))
        var pending: Set<String> = [parsed]
        var snapshotURL: URL?
        func snapshot() throws -> URL {
            let directory = root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appendingPathComponent("log.jsonl")
            try Data().write(to: file)
            snapshotURL = file
            return file
        }
        try WatchLogTransfer.sendPending(&pending, snapshot: snapshot, send: { _, _ in false })
        #expect(pending == [id])
        #expect(!FileManager.default.fileExists(atPath: try #require(snapshotURL).deletingLastPathComponent().path))
        try WatchLogTransfer.sendPending(&pending, snapshot: snapshot, send: { _, sentID in sentID == id })
        #expect(pending.isEmpty)
        #expect(FileManager.default.fileExists(atPath: try #require(snapshotURL).path))
    }

    @Test func rejectsMalformedRequestsWithoutTreatingBatchesAsLogRequests() {
        #expect(WatchLogMessage.requestID(in: [:]) == nil)
        #expect(WatchLogMessage.requestID(in: [WatchLogMessage.requestKey: "not-a-uuid"]) == nil)
        #expect(WatchLogMessage.requestID(in: [WatchLogMessage.requestKey: 4]) == nil)
        #expect(WatchLogMessage.requestID(in: ["body": Data()]) == nil)
        #expect(WatchLogMessage.requestID(in: [WatchLogMessage.requestKey: UUID().uuidString, "body": Data()]) == nil)
    }
}
