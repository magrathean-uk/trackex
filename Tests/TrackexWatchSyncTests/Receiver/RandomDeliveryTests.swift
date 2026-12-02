import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

/// Random drops, repeats, reorderings and watch restarts between the watch queue and the real phone receiver
/// lose and duplicate no point.
@Suite struct RandomDeliveryTests {
    @Test(arguments: UInt64(1)...UInt64(8))
    func randomDropsRepeatsAndRestartsLoseAndDuplicateNoPoint(seed: UInt64) async throws {
        var rng = SplitMix(seed: seed)
        let h = try await ReceiverHarness()
        try await h.launchPhone()
        var appended: [Point] = []
        var inFlight: [WatchBatch] = []
        for _ in 0..<120 { try await step(h, &rng, &appended, &inFlight) }
        _ = try await h.watch.seal()
        // Resend until every batch is acknowledged.
        var rounds = 0
        while !(await h.watch.unacknowledgedSeqs.isEmpty) {
            try await h.resendUnacknowledged()
            try await h.deliverLatestContext()
            rounds += 1
            #expect(rounds < 10)
            if rounds >= 10 { break }
        }
        let stored = try await h.pending()
        #expect(stored == (await h.expected(appended)), "seed \(seed)")
        #expect(Set(stored.map(\.timestamp)).count == stored.count, "seed \(seed)")
    }

    /// One random action: append, seal, deliver (out of order or again), pass the context, restart or resend.
    private func step(_ h: ReceiverHarness, _ rng: inout SplitMix, _ appended: inout [Point], _ inFlight: inout [WatchBatch]) async throws {
        switch rng.next() % 6 {
        case 0:
            let points = (0..<Int(rng.next() % 4 + 1)).map { watchPoint(appended.count + $0) }
            try await h.watch.append(points)
            appended += points
        case 1:
            inFlight += try await h.watch.seal()
        case 2:
            guard !inFlight.isEmpty else { return }
            let index = Int(rng.next() % UInt64(inFlight.count))
            try await h.transfer(inFlight[index])
            if rng.next() % 3 != 0 { inFlight.remove(at: index) }
        case 3:
            if rng.next() % 2 == 0 { try await h.deliverLatestContext() }
        case 4:
            // A restart drops the transfers WatchConnectivity had queued.
            if rng.next() % 4 == 0 {
                try h.restartWatch()
                inFlight.removeAll()
            }
        default:
            inFlight += await h.watch.batchesToSend(outstanding: Set(inFlight.map(\.seq)))
        }
    }
}

/// Deterministic generator so every run explores the same interleavings.
private struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
