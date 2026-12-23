import Foundation
import Synchronization
import TrackexCore

/// Hands Core Location's significant-change, visit and requested fixes to every open subscription, free of Core
/// Location so the host tests cover it. Each subscription gets the next epoch; an event nobody hears goes to the
/// unheard handler with the epoch it was observed at.
final class LocationEventRelay: Sendable {
    private struct Subscribers {
        var open: [UUID: CountingContinuation] = [:]
        var epoch = 0
    }

    private let subscribers = Mutex(Subscribers())
    private let unheardHandler = Mutex<(@Sendable (UnheardLocationEvent) -> Void)?>(nil)

    func setUnheardHandler(_ handler: (@Sendable (UnheardLocationEvent) -> Void)?) {
        unheardHandler.withLock { $0 = handler }
    }

    func subscribe(_ continuation: CountingContinuation) -> (id: UUID, epoch: Int) {
        let id = UUID()
        let epoch = subscribers.withLock { state in
            state.epoch += 1
            state.open[id] = continuation
            return state.epoch
        }
        return (id, epoch)
    }

    func unsubscribe(_ id: UUID) {
        _ = subscribers.withLock { $0.open.removeValue(forKey: id) }
    }

    func broadcast(_ event: LocationEvent) {
        let (open, epoch) = subscribers.withLock { (Array($0.open.values), $0.epoch) }
        for continuation in open { continuation.yield(event) }
        guard open.isEmpty, let handler = unheardHandler.withLock({ $0 }) else { return }
        handler(UnheardLocationEvent(event: event, epoch: epoch))
    }

    /// The zone sleep's backstop: returns once a significant-change, visit or requested fix confirms the exit
    /// (`ZoneExitHysteresis.confirmsExit`); one clearly inside a zone cancels the monitor's tentative exit.
    func waitForFixOutside(_ zones: [ZoneCircle], exits: ZoneExitMonitor) async throws {
        let (stream, raw) = AsyncStream.makeStream(of: LocationEvent.self, bufferingPolicy: .bufferingNewest(16))
        let subscription = subscribe(CountingContinuation(raw)).id
        defer { unsubscribe(subscription) }
        for await event in stream {
            let sample: LocationSample
            switch event {
            case .sample(let fix), .visit(_, let fix): sample = fix
            default: continue
            }
            if ZoneExitHysteresis.confirmsExit(sample, from: zones) { return }
            await exits.noteFallback(event, in: zones, now: Date())
        }
        throw CancellationError()
    }
}

/// Wraps a stream continuation: once `finish` is called nothing more is admitted, and every event the
/// full buffer dropped is counted.
final class CountingContinuation: Sendable {
    private let continuation: AsyncStream<LocationEvent>.Continuation
    private let state = Mutex<(sealed: Bool, dropped: Int)>((false, 0))

    init(_ continuation: AsyncStream<LocationEvent>.Continuation) { self.continuation = continuation }

    var dropped: Int { state.withLock { $0.dropped } }

    func yield(_ event: LocationEvent) {
        state.withLock { state in
            guard !state.sealed else { return }
            if case .dropped = continuation.yield(event) { state.dropped += 1 }
        }
    }

    func finish() {
        state.withLock { $0.sealed = true }
        continuation.finish()
    }
}
