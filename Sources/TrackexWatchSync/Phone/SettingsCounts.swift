import Foundation
import Observation

/// The two counts Settings reads from the store, and which event asks for which. The screen reports each event once
/// and reads nothing itself; a count is read as `CoalescedReload` says, so events in a row share a read.
@MainActor
@Observable
public final class SettingsCounts {
    public enum Event: CaseIterable, Sendable {
        /// The screen came up: at first, from another tab, or back from one of its pages.
        case appeared
        /// The app came to the front.
        case foreground
        /// The Zones page has gone; a save made there may have ended only now.
        case zonesClosed
        /// The zones came back from a backup, or were chosen by hand.
        case zonesSettled
        /// A new context from the Watch.
        case watchContext
        /// The phone acknowledged a Watch batch, which need not change the outbox.
        case watchAcknowledged
        case outboxChanged

        var readsZones: Bool { self == .appeared || self == .zonesClosed || self == .zonesSettled }
        var readsWatchBatches: Bool { self != .zonesClosed && self != .zonesSettled }
    }

    /// How the counts are read; nil for one that cannot be.
    public struct Readers {
        let zones: @MainActor () async -> Int?
        let watchBatches: @MainActor () async -> Int?

        public init(zones: @escaping @MainActor () async -> Int?, watchBatches: @escaping @MainActor () async -> Int?) {
            self.zones = zones
            self.watchBatches = watchBatches
        }
    }

    /// Nil until the first read, and when the newest one failed.
    public private(set) var zones: Int?
    /// Groups of points the Watch has sent or sealed that are not saved here yet; nil as for `zones`.
    public private(set) var watchBatches: Int?

    @ObservationIgnored private let zoneReads = CoalescedReload()
    @ObservationIgnored private let watchReads = CoalescedReload()

    public init() {}

    public func handle(_ event: Event, reading: Readers) {
        if event.readsZones { zoneReads.request(reading.zones) { [weak self] in self?.zones = $0 } }
        if event.readsWatchBatches { watchReads.request(reading.watchBatches) { [weak self] in self?.watchBatches = $0 } }
    }
}
