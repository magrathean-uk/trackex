import Foundation
import TrackexCore

/// The history the app reads: the sample while sample data is on, else the real one. Decided per call, so
/// entering or leaving takes effect at the next read and the two never mix in one value.
public struct SampleSwitchedHistory: HistoryReading {
    let real: any HistoryReading
    let sample: any HistoryReading
    let sampleData: SampleDataSwitch

    public init(real: any HistoryReading, sample: any HistoryReading, sampleData: SampleDataSwitch) {
        self.real = real
        self.sample = sample
        self.sampleData = sampleData
    }

    /// Reads from the source the switch selects and reads again when the switch changed during the await, so a
    /// sample read never lands after leaving and a real read never lands after entering.
    private func read<Value>(_ body: (any HistoryReading) async throws -> Value) async throws -> Value {
        while true {
            let before = sampleData.current
            let source = before.isOn ? sample : real
            do {
                let value = try await body(source)
                if sampleData.current.generation == before.generation { return value }
            } catch {
                if sampleData.current.generation == before.generation { throw error }
            }
        }
    }

    public func days(from start: LocalDay, to end: LocalDay) async throws -> HistoryValue<[DaySummary]> {
        try await read { try await $0.days(from: start, to: end) }
    }

    public func savedDays(from start: LocalDay, to end: LocalDay) async -> HistoryValue<[DaySummary]>? {
        try? await read { await $0.savedDays(from: start, to: end) }
    }

    public func day(_ date: LocalDay) async throws -> HistoryValue<DayDetail> { try await read { try await $0.day(date) } }

    public func tracks(period: TrackPeriod, level: Int) async throws -> HistoryValue<TrackSet> {
        try await read { try await $0.tracks(period: period, level: level) }
    }

    public func clipCircles() async throws -> [ZoneCircle] { try await read { try await $0.clipCircles() } }
    /// Without it the map never learns of a local day deletion before the hub confirms it (#170).
    public func dayDeletions() async throws -> [LocalDay: Int64] { try await read { try await $0.dayDeletions() } }
    public func purgedAreas() async throws -> [PurgedArea] { try await read { try await $0.purgedAreas() } }
    public func clipRules() async throws -> ClipRules { try await read { try await $0.clipRules() } }
    public func clipRuleChanges() -> AsyncStream<Int64> {
        sampleData.isOn ? sample.clipRuleChanges() : real.clipRuleChanges()
    }
    public func rulesRevisionNow() -> Int64? { sampleData.isOn ? nil : real.rulesRevisionNow() }
    public func invalidate(after target: DeletionTarget) async {
        guard !sampleData.isOn else { return }
        await real.invalidate(after: target)
    }
}

/// The point sinks while sample data is on: every write is refused, so a watch batch or an import stays with its
/// sender to be sent again once sample data is left, rather than being stored next to the sample or lost.
public struct SampleSwitchedSink: PointSink {
    let real: any PointSink
    let sampleData: SampleDataSwitch

    public init(real: any PointSink, sampleData: SampleDataSwitch) {
        self.real = real
        self.sampleData = sampleData
    }

    public func commit(_ points: [Point], origin: PointOrigin, endOfStream: Bool) async throws -> PointSinkReceipt {
        guard !sampleData.isOn else { throw SampleDataError.sampleDataActive }
        return try await real.commit(points, origin: origin, endOfStream: endOfStream)
    }

    public func ackedSeq(installID: UUID) async throws -> Int { try await real.ackedSeq(installID: installID) }

    public func raiseFloor(installID: UUID, ackedThrough: Int) async throws -> PointSinkReceipt {
        guard !sampleData.isOn else { throw SampleDataError.sampleDataActive }
        return try await real.raiseFloor(installID: installID, ackedThrough: ackedThrough)
    }
}

/// The outbox the features see: no flush while sample data is on (uploads off).
public struct SampleSwitchedOutbox: Outbox {
    let real: any Outbox
    public let sampleData: SampleDataSwitch

    public init(real: any Outbox, sampleData: SampleDataSwitch) {
        self.real = real
        self.sampleData = sampleData
    }

    public func flush() async {
        guard !sampleData.isOn else { return }
        await real.flush()
    }

    public func status() async throws -> OutboxStatus { try await real.status() }
    public func statusUpdates() -> AsyncStream<OutboxStatus> { real.statusUpdates() }
}

/// The zones while sample data is on: read as they are (the watch and the zone gate keep the owner's real
/// zones), never changed, so nothing new reaches the store or its iCloud Keychain backup.
public struct SampleSwitchedZones: ZoneStoring {
    let real: any ZoneStoring
    let sampleData: SampleDataSwitch

    public init(real: any ZoneStoring, sampleData: SampleDataSwitch) {
        self.real = real
        self.sampleData = sampleData
    }

    public func zones() async throws -> [Zone] { try await real.zones() }

    public func save(_ zone: Zone) async throws {
        guard !sampleData.isOn else { throw SampleDataError.sampleDataActive }
        try await real.save(zone)
    }

    public func remove(id: UUID) async throws {
        guard !sampleData.isOn else { throw SampleDataError.sampleDataActive }
        try await real.remove(id: id)
    }

    public func updates() -> AsyncStream<[Zone]> { real.updates() }

    /// The zones as the history screens see them: none while sample data is on, so a real zone never clips
    /// the sample. The watch and the zone gates keep reading `self`.
    public var forReaders: any ZoneStoring { SampleHiddenZones(real: real, sampleData: sampleData) }
}

/// `SampleSwitchedZones.forReaders`: the real zones, or none while sample data is on; never changed.
struct SampleHiddenZones: ZoneStoring {
    let real: any ZoneStoring
    let sampleData: SampleDataSwitch

    func zones() async throws -> [Zone] {
        let zones = try await real.zones()
        return sampleData.isOn ? [] : zones
    }

    func save(_ zone: Zone) async throws { throw SampleDataError.sampleDataActive }
    func remove(id: UUID) async throws { throw SampleDataError.sampleDataActive }

    func updates() -> AsyncStream<[Zone]> {
        let source = real.updates(), sampleData = sampleData
        return AsyncStream { continuation in
            let task = Task {
                for await zones in source { continuation.yield(sampleData.isOn ? [] : zones) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Deletions while sample data is on: refused, since the sample is not the owner's history.
public struct SampleSwitchedDeletions: DeletionCoordinator {
    let real: any DeletionCoordinator
    let sampleData: SampleDataSwitch

    public init(real: any DeletionCoordinator, sampleData: SampleDataSwitch) {
        self.real = real
        self.sampleData = sampleData
    }

    public func delete(_ target: DeletionTarget) async throws -> DeletionTicket {
        guard !sampleData.isOn else { throw SampleDataError.sampleDataActive }
        return try await real.delete(target)
    }

    public func state(of id: DeletionID) async throws -> DeletionState { try await real.state(of: id) }
    public func updates(for id: DeletionID) -> AsyncStream<DeletionState> { real.updates(for: id) }
    /// None while sample data is on: a real pending deletion never hides a sample day.
    public func pending() async throws -> [DeletionTicket] {
        let pending = try await real.pending()
        return sampleData.isOn ? [] : pending
    }
    /// None while sample data is on, as `pending`: the days are the owner's.
    public func refusedDays() async throws -> [DeletionTicket] {
        let refused = try await real.refusedDays()
        return sampleData.isOn ? [] : refused
    }
}

/// Route tiles while sample data is on: off. No tile is read from memory, disk or the hub and none is drawn, so
/// the map draws the sample alone from the switched history; leaving hands every call back to the real store.
/// A refresh or load begun before entering returns nothing once it finishes in sample mode.
public final class SampleSwitchedRouteTiles: RouteTileProviding, Sendable {
    let real: any RouteTileProviding
    let sampleData: SampleDataSwitch

    public init(real: any RouteTileProviding, sampleData: SampleDataSwitch) {
        self.real = real
        self.sampleData = sampleData
    }

    public func cachedTile(_ key: RouteTileKey) -> RouteTile? {
        sampleData.isOn ? nil : real.cachedTile(key)
    }

    public func load(_ keys: [RouteTileKey]) async -> [RouteTileKey] {
        guard !sampleData.isOn else { return [] }
        let changed = await real.load(keys)
        return sampleData.isOn ? [] : changed
    }

    public func load(_ keys: [RouteTileKey], onChange: @escaping @Sendable ([RouteTileKey]) -> Void) async {
        guard !sampleData.isOn else { return }
        let sampleData = sampleData
        await real.load(keys) { changed in
            if !sampleData.isOn { onChange(changed) }
        }
    }

    public func refresh() async -> RouteTileRefresh {
        guard !sampleData.isOn else { return .none }
        let value = await real.refresh()
        return sampleData.isOn ? .none : value
    }

    public func checkDeletions() async -> Bool {
        guard !sampleData.isOn else { return false }
        let allowed = await real.checkDeletions()
        return allowed && !sampleData.isOn
    }

    public func noteHubDays(_ days: Set<LocalDay>) async {
        guard !sampleData.isOn else { return }
        await real.noteHubDays(days)
    }

    public func retryDate(for keys: [RouteTileKey]) -> Date? {
        sampleData.isOn ? nil : real.retryDate(for: keys)
    }

    public func trimMemory() { real.trimMemory() }

    /// The track reader's hold reaches the real store (APP-04); none passes while sample data is on, when the
    /// map reads the sample alone.
    public func holdForRecovery(_ reason: RouteTileRecoveryHold) {
        guard !sampleData.isOn else { return }
        real.holdForRecovery(reason)
    }

    /// Registered on the real store whatever the mode, so holds found by tile requests reach the map once sample
    /// data is left; none is reported while it is on.
    public func observeRecoveryHolds(_ observer: @escaping @Sendable (RouteTileRecoveryHold) -> Void) {
        let sampleData = sampleData
        real.observeRecoveryHolds { reason in
            if !sampleData.isOn { observer(reason) }
        }
    }
}
