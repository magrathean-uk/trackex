import Foundation
import TrackexCore

/// Owns every field of the interface 7 phone context and publishes it whole whenever any field
/// changes and on every launch, so no update drops another field: a zone edit keeps the latest
/// acknowledgement, an acknowledgement keeps the zones. `configVersion` rises when the zones
/// change; a changed threshold is put in as the context goes out (`LivePhoneContext`). A publish that
/// throws leaves the state as set; `publish()` sends it again.
///
/// Zones are unknown until they were set once (the `zones` init argument, `launch(zones:)` or `setZones`)
/// from a successful read: until then every publish throws `ZonesUnknown`, because an empty list sent for a
/// failed read would wake the watch's GPS inside a zone. Acknowledgements and settings are still kept and go
/// out with the first publish after the zones are known.
///
/// `zonesGeneration` rises with every zone update, so a launch whose zone snapshot was read before a
/// newer update (`launch(zones:ack:zonesAsOf:)`) keeps the newer zones and still takes the acknowledgement.
public actor PhoneContextPublisher {
    public typealias Send = @Sendable (PhoneContext) async throws -> Void

    /// Thrown by every publish while no zone list has been set.
    public struct ZonesUnknown: Error, Equatable {}

    private var zones: [ZoneCircle]
    /// False until the zones were set once; the initial `[]` is a placeholder, not a read.
    private var zonesKnown: Bool
    private let staleAfterSeconds: Int
    private var configVersion: Int
    /// Rises with every zone update; Int64 so it cannot wrap on a 32-bit watch build.
    public private(set) var zonesGeneration: Int64 = 0
    private var ack: WatchAck?
    /// A launch is sending; the others wait for its end.
    private var launching = false
    private var launchWaiters: [CheckedContinuation<Void, Never>] = []
    private let now: @Sendable () -> Date
    private let send: Send

    public init(
        zones: [ZoneCircle]? = nil, staleAfterSeconds: Int = 300, configVersion: Int = 1,
        ack: WatchAck? = nil, now: @escaping @Sendable () -> Date = { Date() }, send: @escaping Send
    ) {
        self.zones = zones ?? []
        zonesKnown = zones != nil
        self.staleAfterSeconds = Self.clamp(staleAfterSeconds)
        self.configVersion = max(1, configVersion)
        self.ack = ack
        self.now = now
        self.send = send
    }

    /// The context as it would be sent now.
    public func current() -> PhoneContext {
        PhoneContext(
            heartbeatAt: now(), zones: zones, staleAfterSeconds: staleAfterSeconds,
            configVersion: configVersion, ack: ack)
    }

    /// Every launch: sends the stored settings and acknowledgement (`ack` nil keeps the one held).
    /// `zonesAsOf` is the `zonesGeneration` read before `zones` was: after a newer zone update the
    /// snapshot is dropped and the held zones go out. Nil applies `zones` unconditionally. A context `unless` answers
    /// true for is kept and not sent: another launch path sent it (`LaunchContext`).
    @discardableResult
    public func launch(
        zones: [ZoneCircle]? = nil, ack: WatchAck? = nil, zonesAsOf: Int64? = nil,
        unless: @Sendable (PhoneContext) -> Bool = { _ in false }
    ) async throws -> PhoneContext {
        if let zones, zonesAsOf.map({ $0 == zonesGeneration }) ?? true { replaceZones(zones) }
        if let ack { self.ack = Self.newer(ack, than: self.ack) }
        // One launch path at a time, so `unless` knows what came of the send before it.
        while launching { await withCheckedContinuation { launchWaiters.append($0) } }
        launching = true
        defer {
            launching = false
            let waiting = launchWaiters
            launchWaiters = []
            waiting.forEach { $0.resume() }
        }
        if zonesKnown {
            let context = current()
            if unless(context) { return context }
        }
        return try await publish()
    }

    @discardableResult
    public func setZones(_ zones: [ZoneCircle]) async throws -> PhoneContext {
        replaceZones(zones)
        return try await publish()
    }

    /// A committed batch moved the acknowledgement; it only grows within an install.
    @discardableResult
    public func setAck(_ ack: WatchAck) async throws -> PhoneContext {
        self.ack = Self.newer(ack, than: self.ack)
        return try await publish()
    }

    /// Heartbeat timer or retry: the whole context with a fresh heartbeat.
    @discardableResult
    public func publish() async throws -> PhoneContext {
        guard zonesKnown else { throw ZonesUnknown() }
        let context = current()
        try await send(context)
        return context
    }

    private func replaceZones(_ new: [ZoneCircle]) {
        zonesGeneration += 1
        zonesKnown = true
        guard new != zones else { return }
        zones = new
        configVersion += 1
    }

    private static func clamp(_ seconds: Int) -> Int { min(max(seconds, 30), 3600) }

    /// A later acknowledgement of the same install replaces the held one only when it is higher.
    private static func newer(_ new: WatchAck, than held: WatchAck?) -> WatchAck {
        guard let held, held.installID == new.installID else { return new }
        return new.ackedSeq >= held.ackedSeq ? new : held
    }
}

/// The phone's settings that every context carries besides the heartbeat and the acknowledgement.
public struct PhoneContextSettings: Sendable, Hashable {
    public var zones: [ZoneCircle]
    public var staleAfterSeconds: Int
    public var configVersion: Int

    public init(zones: [ZoneCircle], staleAfterSeconds: Int, configVersion: Int) {
        self.zones = zones
        self.staleAfterSeconds = staleAfterSeconds
        self.configVersion = configVersion
    }
}
