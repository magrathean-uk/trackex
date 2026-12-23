import Foundation
import Observation
import TrackexCore

/// The step between a kept fix and the queue: filter input waits here until the points it releases are saved with the
/// filter state after them. Nothing is dropped while the queue cannot be opened or written, and there is no cap: the
/// next write replays everything from the saved filter state. The caller runs one write at a time.
@MainActor
@Observable
public final class PointRecorder {
    /// The filter state saved with the points, and how many waiting inputs they came from.
    public struct Written: Equatable, Sendable {
        public let state: ZoneFilterState
        public let inputs: Int
    }

    /// A write failed and the inputs are held only in memory; the status screen shows it.
    public private(set) var isFailing = false
    @ObservationIgnored private var waiting: [FilterInput] = []
    @ObservationIgnored private var retryQueued = false
    @ObservationIgnored private let filter: any ZoneFiltering

    public init(filter: any ZoneFiltering = ZoneFilter()) { self.filter = filter }

    public var waitingInputs: Int { waiting.count }

    public func add(_ input: FilterInput) { waiting.append(input) }

    /// Replays the waiting inputs, saves what they release and only then forgets them. The queue's own checkpoint is
    /// the one saved with its points; `stored`, the tracker's copy, may be a write behind it. `zones` is read once the
    /// queue has answered, so zones that arrived meanwhile count.
    public func write(
        to queue: WatchBatchQueue, orStored stored: ZoneFilterState, zones: () -> [ZoneCircle]
    ) async throws -> Written {
        var state = await queue.filterState(orStored: stored)
        let inputs = waiting.count
        let released = waiting.replay(through: filter, zones: zones(), state: &state)
        try await queue.append(released, filterState: state)
        waiting.removeFirst(inputs)
        return Written(state: state, inputs: inputs)
    }

    /// Notes a failed write; true for the first of an outage.
    public func failed() -> Bool {
        defer { isFailing = true }
        return !isFailing
    }

    /// Ends an outage; true when there was one. Called once the counts on screen include the points just written.
    public func recovered() -> Bool {
        guard isFailing else { return false }
        isFailing = false
        return true
    }

    /// True when a retry is needed and none is queued yet; it then counts as queued until `retryStarted`.
    public func queuesRetry() -> Bool {
        guard !waiting.isEmpty, !retryQueued else { return false }
        retryQueued = true
        return true
    }

    public func retryStarted() { retryQueued = false }

    /// Forgets everything, for an erase.
    public func reset() {
        waiting = []
        isFailing = false
        retryQueued = false
    }
}
