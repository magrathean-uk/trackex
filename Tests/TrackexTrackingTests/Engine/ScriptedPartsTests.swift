import Foundation
import Testing
import TrackexCore
@testable import TrackexTracking

/// The test doubles the engine tests rely on: a fault here would let an engine fault pass.
@MainActor
@Suite struct ScriptedPartsTests {
    enum Cancellation: CaseIterable { case beforeTheWait, asItRegisters, onceItWaits }

    /// Waits for the zone exit; true when the wait took it, false when it was cancelled.
    private func wait(on source: ScriptedLocationSource, finished: Flag) -> Task<Bool, Never> {
        Task {
            defer { finished.set() }
            do {
                try await source.waitUntilOutside([])
                return true
            } catch {
                return false
            }
        }
    }

    @Test(arguments: Cancellation.allCases, [false, true])
    func aCancelledWaitLeavesTheExitToALiveOne(cancellation: Cancellation, holds: Bool) async {
        let registered = Flag()
        let source = ScriptedLocationSource(segments: [], holdsCancelledWaits: holds, beforeWaitRegisters: {
            guard cancellation == .asItRegisters, !registered.isSet else { return }
            registered.set()
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let cancelledFinished = Flag(), liveFinished = Flag()
        let cancelled = wait(on: source, finished: cancelledFinished)
        // Both run on the main actor, so the task has not started yet.
        if cancellation == .beforeTheWait { cancelled.cancel() }
        if cancellation == .onceItWaits {
            await settle("the wait registers") { source.isWaiting }
            cancelled.cancel()
        }
        await settle("the cancelled wait is held or over") {
            holds ? source.heldCancelledWaits == 1 : cancelledFinished.isSet
        }
        #expect(!source.isWaiting)

        source.exitZones()
        let live = wait(on: source, finished: liveFinished)
        await settle("the live wait takes the exit") { liveFinished.isSet }
        #expect(source.heldCancelledWaits == (holds ? 1 : 0), "the exit does not release a held wait")
        source.releaseCancelled()
        // Only after a failure above is a wait still open here; let it return, so the test ends.
        if !liveFinished.isSet { source.exitZones() }
        #expect(await live.value)
        #expect(await cancelled.value == false)
    }

    /// One commit and how many points the sink stores for it.
    private struct Delivery {
        var points: [Point]
        var endOfStream: Bool
        var stored: Int
    }

    @Test func aReceiptCountsWhatTheSinkStored() async throws {
        let sink = RecordingPointSink(zones: [Fix.zone(north: 300, radius: 100)])
        func fix(_ seconds: TimeInterval, _ metres: Double) -> Point {
            TrackingPipeline.point(from: Fix.sample(at: seconds, north: metres))
        }
        let commits = [
            Delivery(points: [fix(0, 0)], endOfStream: false, stored: 0),  // held until its successor is known
            Delivery(points: [fix(10, 50)], endOfStream: false, stored: 1),  // releases the first, is held itself
            Delivery(points: [fix(20, 300)], endOfStream: false, stored: 2),  // inside: the held fix and the edge going in
            Delivery(points: [fix(30, 310)], endOfStream: false, stored: 0),  // still inside
            Delivery(points: [fix(100, 1000)], endOfStream: false, stored: 1),  // the edge coming out only; the fix is held
            Delivery(points: [], endOfStream: true, stored: 1),  // the end of the stream releases it
            Delivery(points: [], endOfStream: true, stored: 0)  // nothing left
        ]
        for (index, commit) in commits.enumerated() {
            let before = sink.stored.count
            let receipt = try await sink.commit(commit.points, origin: .phone, endOfStream: commit.endOfStream)
            #expect(receipt.stored == sink.stored.count - before, "commit \(index)")
            #expect(receipt.stored == commit.stored, "commit \(index)")
        }
        #expect(sink.stored.map(\.synthetic) == [false, false, true, true, false])
    }
}
