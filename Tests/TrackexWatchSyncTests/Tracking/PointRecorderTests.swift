import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// The write that keeps a fix: nothing waiting is forgotten before the queue has saved it.
@Suite @MainActor struct PointRecorderTests {
    private let track = (0..<30).map { watchPoint($0 * 10) }

    @Test func aFailedWriteKeepsItsInputsAndTheNextOneSavesThemOnce() async throws {
        let storage = MemoryPersistence()
        let queue = try WatchBatchQueue(persistence: storage)
        let recorder = PointRecorder()
        recorder.add(.points(Array(track[..<10])))
        let first = try await recorder.write(to: queue, orStored: ZoneFilterState(), zones: { [] })
        let saved = await queue.pendingPointCount

        storage.setFailSaves(true)
        recorder.add(.points(Array(track[10...])))
        await #expect(throws: ScriptedFailure.self) {
            try await recorder.write(to: queue, orStored: first.state, zones: { [] })
        }
        #expect(recorder.waitingInputs == 1)
        #expect(await queue.pendingPointCount == saved)

        storage.setFailSaves(false)
        recorder.add(.finish)
        let second = try await recorder.write(to: queue, orStored: first.state, zones: { [] })
        #expect(second.inputs == 2)
        #expect(recorder.waitingInputs == 0)
        let points = try await queue.seal().flatMap(\.points)
        #expect(points.map(\.timestamp) == track.map(\.timestamp), "every fix once, in order")
    }

    @Test func anOutageIsReportedOnceAndOneRetryIsQueued() {
        let recorder = PointRecorder()
        #expect(!recorder.queuesRetry(), "nothing waits")
        recorder.add(.finish)
        #expect(recorder.failed() && !recorder.failed())
        #expect(recorder.queuesRetry() && !recorder.queuesRetry())
        recorder.retryStarted()
        #expect(recorder.queuesRetry())
        #expect(recorder.recovered() && !recorder.recovered())
    }
}
