import Foundation
import Testing
@testable import Trackex

@Suite @MainActor struct DiagnosticsExportTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("trackex-export-\(UUID().uuidString).json")
    }

    /// Leaving cancels the export, which still writes its file afterwards: nothing may be left or shared.
    @Test func aFileWrittenAfterLeavingIsDeleted() async throws {
        let url = scratch()
        defer { try? FileManager.default.removeItem(at: url) }
        let (gate, open) = AsyncStream<Void>.makeStream()
        let started = Locked(false), handedOn = Locked(false)
        var run: ZonesExportRun? = ZonesExportRun()
        run?.start(export: {
            started.mutate { $0 = true }
            // Not ended by cancellation, like a store read that is already under way.
            await Task.detached { for await _ in gate {} }.value
            try Data("{\"zones\":[]}".utf8).write(to: url)
            return url
        }, finished: { _ in handedOn.mutate { $0 = true } })
        #expect(await LaunchMigrationTests.eventually { started.value })

        run?.cancel()
        let left = run
        run = nil
        open.finish()
        await left?.settled()

        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!handedOn.value)
    }

    @Test func anExportThatStaysIsHandedOnWithItsFile() async throws {
        let url = scratch()
        defer { try? FileManager.default.removeItem(at: url) }
        let shared = Locked<URL?>(nil)
        let run = ZonesExportRun()
        run.start(export: {
            try Data("{\"zones\":[]}".utf8).write(to: url)
            return url
        }, finished: { result in shared.mutate { $0 = try? result.get() } })
        await run.settled()

        #expect(shared.value == url)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }
}
