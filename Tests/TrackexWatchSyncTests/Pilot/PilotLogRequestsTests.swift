import Foundation
import Testing

@Suite(.timeLimit(.minutes(1))) struct PilotLogRequestsTests {
    @Test func queuedRequestCompletesOnlyAfterTheMatchingWatchFileIsSaved() async throws {
        let requests = PilotLogRequests()
        let file = URL(fileURLWithPath: "/watch-logs/export.jsonl")
        let received = try await requests.request { id in
            // The stub crosses the same request parser as the watch's WCSession delegate.
            let requestID = PilotLogMessage.requestID(in: [PilotLogMessage.requestKey: id])
            #expect(requestID == id)
            Task {
                await requests.complete(id: UUID().uuidString, result: .success(file))
                await requests.complete(id: id, result: .success(file))
            }
        }
        #expect(received == file)
    }

    @Test func timeoutFailsThenANewRequestCanSucceed() async throws {
        let requests = PilotLogRequests()
        let (sent, input) = AsyncStream<String>.makeStream()
        var ids = sent.makeAsyncIterator()
        await #expect(throws: PilotLogRequests.Failure.timedOut) {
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
        let requests = PilotLogRequests()
        await #expect(throws: PilotLogRequests.Failure.unavailable) {
            _ = try await requests.request { _ in throw PilotLogRequests.Failure.unavailable }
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
        let requests = PilotLogRequests()
        let (sent, input) = AsyncStream<String>.makeStream()
        var ids = sent.makeAsyncIterator()
        let export = Task { try await requests.request { input.yield($0) } }
        let id = try #require(await ids.next())
        export.cancel()
        await #expect(throws: CancellationError.self) { try await export.value }
        await requests.complete(id: id, result: .success(URL(fileURLWithPath: "/late.jsonl")))
        input.finish()
    }

    @Test func unreachableWatchStillExportsPhoneAndReceivedLogs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let watch = directory.appendingPathComponent("watch.jsonl")
        try Data().write(to: watch)
        let phone = directory.appendingPathComponent("phone.jsonl")
        let result = try await PilotLogExport.collect(
            request: { throw PilotLogRequests.Failure.unavailable }, phone: { phone }, watchDirectory: directory)
        #expect(result.watchIncomplete)
        // The received watch log goes out as a stripped copy under its own name, never the file as it arrived.
        #expect(result.urls.count == 2)
        #expect(result.urls.first?.resolvingSymlinksInPath() == phone.resolvingSymlinksInPath())
        #expect(result.urls.last?.lastPathComponent == watch.lastPathComponent)
        #expect(result.urls.last?.resolvingSymlinksInPath() != watch.resolvingSymlinksInPath())
    }

    @Test func onlyTheNewestReceivedWatchLogIsKept() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let older = directory.appendingPathComponent("older.jsonl")
        let newest = directory.appendingPathComponent("newest.jsonl")
        try Data().write(to: older)
        try Data().write(to: newest)
        PilotLogExport.keepOnly(newest, in: directory)
        let left = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        #expect(left.map(\.lastPathComponent) == ["newest.jsonl"])
    }

    @Test func watchRequestRetriesFailedTransferAndCleansSnapshot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString
        let parsed = try #require(PilotLogMessage.requestID(in: [PilotLogMessage.requestKey: id]))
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
        try PilotLogTransfer.sendPending(&pending, snapshot: snapshot, send: { _, _ in false })
        #expect(pending == [id])
        #expect(!FileManager.default.fileExists(atPath: try #require(snapshotURL).deletingLastPathComponent().path))
        try PilotLogTransfer.sendPending(&pending, snapshot: snapshot, send: { _, sentID in sentID == id })
        #expect(pending.isEmpty)
        #expect(FileManager.default.fileExists(atPath: try #require(snapshotURL).path))
    }

    @Test func rejectsMalformedRequestsWithoutTreatingBatchesAsLogRequests() {
        #expect(PilotLogMessage.requestID(in: [:]) == nil)
        #expect(PilotLogMessage.requestID(in: [PilotLogMessage.requestKey: "not-a-uuid"]) == nil)
        #expect(PilotLogMessage.requestID(in: [PilotLogMessage.requestKey: 4]) == nil)
        #expect(PilotLogMessage.requestID(in: ["body": Data()]) == nil)
        #expect(PilotLogMessage.requestID(in: [PilotLogMessage.requestKey: UUID().uuidString, "body": Data()]) == nil)
    }
}
