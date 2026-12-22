import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// Sleeps that wait until the test releases them, and do not stop when cancelled: a timer that was replaced but
/// had already finished sleeping.
private final class HeldSleeps: Sendable {
    private let held = Mutex<[CheckedContinuation<Void, Never>]>([])

    var started: Int { held.withLock { $0.count } }

    var sleep: @Sendable (TimeInterval) async throws -> Void {
        { [self] _ in await withCheckedContinuation { continuation in held.withLock { $0.append(continuation) } } }
    }

    func release(_ index: Int) { held.withLock { $0[index] }.resume() }
}

@Suite struct OutboxBackoffTimerTests {
    /// The first timer is replaced by a second after another failure, then wakes late: it must neither clear the
    /// second timer's deadline nor flush early.
    @Test func aSupersededTimerThatWakesLateLeavesTheNewDeadlineAlone() async throws {
        let sleeps = HeldSleeps()
        let rig = try OutboxRig(sleep: sleeps.sleep)
        try await rig.commit(outboxTrack(from: 0, count: 3))
        await rig.hub.script(.fail(.unreachable), .fail(.unreachable))
        await rig.outbox.flush()
        try await eventually("the first timer sleeps") { sleeps.started == 1 }
        rig.clock.advance(5)
        await rig.outbox.flush()
        try await eventually("the second timer sleeps") { sleeps.started == 2 }
        let deadline = rig.clock.now.addingTimeInterval(10)
        #expect(await rig.outbox.nextRetry == deadline)
        #expect(await rig.hub.calls == [.ingest(3), .ingest(3)])

        sleeps.release(0)
        // Nothing may change while the late timer gets its turn; an early flush would send again and clear the deadline.
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(5))
            #expect(await rig.outbox.nextRetry == deadline)
            #expect(await rig.hub.calls.count == 2)
        }
        sleeps.release(1)
        try await eventually("the current timer retries") { await rig.hub.calls.count == 3 }
        #expect(await rig.outbox.nextRetry == nil)
    }
}
