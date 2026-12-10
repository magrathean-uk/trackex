import Foundation
import Testing
import TrackexWatchSync
@testable import Trackex

@Suite @MainActor struct ResetTrackexTests {
    @Test func runsEveryStepInOrder() async {
        var seen: [ResetTrackex.Step] = []
        let reset = ResetTrackex { step in
            seen.append(step)
            return step == .eraseWatch ? .erased : nil
        }

        let result = await reset.run()

        #expect(seen == [.saveRequest, .stopTracking, .cancelUploads, .cancelImports, .closeStore,
                         .eraseFiles, .clearSettings, .clearPairing, .clearZones, .eraseWatch, .finish])
        #expect(result.failed.isEmpty)
        #expect(result.watch == .erased)
    }

    @Test func aFailureIsReportedAfterTheRemainingEraseSteps() async {
        var seen: [ResetTrackex.Step] = []
        let reset = ResetTrackex { step in
            seen.append(step)
            if step == .eraseFiles { throw CocoaError(.fileWriteNoPermission) }
            return step == .eraseWatch ? .queued : nil
        }

        let result = await reset.run()

        #expect(seen.suffix(4) == [.clearSettings, .clearPairing, .clearZones, .eraseWatch])
        #expect(result.failed == [.eraseFiles])
        #expect(result.watch == .queued)
    }

    @Test func anUnreachableWatchHasADurableRequestAndOldTrafficIsDropped() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("erase.json")
        let journal = WatchEraseJournal(url: file)
        let request = WatchErase()
        let delivery = WatchEraseDelivery(queue: journal.queue) { command in
            #expect(journal.pending() == command)
            return nil
        }

        #expect(try await delivery.send(request) == .queued)
        let reloaded = WatchEraseJournal(url: file)
        #expect(reloaded.pending() == request)
        #expect(!reloaded.allowsTraffic(sentAt: Date()))
        let receipt = WatchErase.Receipt(id: request.id)
        try reloaded.acknowledge(receipt)
        #expect(reloaded.completed(request))
        #expect(reloaded.pending() == nil)
        #expect(!reloaded.allowsTraffic(sentAt: receipt.erasedAt.addingTimeInterval(-1)))
        #expect(!reloaded.allowsTraffic(sentAt: nil))
        #expect(reloaded.allowsTraffic(sentAt: receipt.erasedAt.addingTimeInterval(1)))
    }
}
