import Foundation
import Testing
import TrackexCore
import TrackexWatchSync

private struct PilotZones: ZoneStoring {
    func zones() async throws -> [Zone] { [] }
    func save(_ zone: Zone) async throws {}
    func remove(id: UUID) async throws {}
    func updates() -> AsyncStream<[Zone]> { AsyncStream { $0.finish() } }
}

/// The launch restore, opened by the test.
private actor RestoreLatch {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var waiting = false

    func wait() async {
        if isOpen { return }
        waiting = true
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

private final class SentCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

/// Zones that exist only once the restore has run; read before it, the list would be empty.
private struct RestoredZones: ZoneStoring {
    let after: [Zone]

    func zones() async throws -> [Zone] { after }
    func save(_ zone: Zone) async throws {}
    func remove(id: UUID) async throws {}
    func updates() -> AsyncStream<[Zone]> {
        let zones = after
        return AsyncStream { continuation in
            continuation.yield(zones)
        }
    }
}

private actor PilotSendStub {
    let sent: AsyncStream<PhoneContext>.Continuation
    private var failNext = true

    init(sent: AsyncStream<PhoneContext>.Continuation) { self.sent = sent }

    func send(_ context: PhoneContext) throws {
        sent.yield(context)
        if failNext { failNext = false; throw ScriptedFailure() }
    }
}

/// The linked sources are the app's actual platform-independent pilot wiring, compiled on the host.
@Suite(.timeLimit(.minutes(1))) struct PilotControlsTests {
    private func settings() -> PilotSettingsStore {
        PilotSettingsStore(defaults: UserDefaults(suiteName: "pilot-tests-\(UUID().uuidString)")!)
    }

    @Test func diagnosticsEditsRebuildTheWholeContextWithoutRelaunch() async throws {
        let settings = settings()
        let (sent, input) = AsyncStream<PhoneContext>.makeStream()
        var contexts = sent.makeAsyncIterator()
        let phone = ContextPublisher(zoneStore: PilotZones(), settings: settings) { input.yield($0) }
        defer { phone.stop(); input.finish() }
        let storedZone = ZoneCircle(centre: Coordinate(latitude: 1, longitude: 1), radiusMetres: 200)
        let ack = WatchAck(installID: UUID(), ackedSeq: 7)
        _ = try await phone.publisher.launch(zones: [storedZone], ack: ack)
        let initial = try #require(await contexts.next())
        settings.update { $0.staleAfterSeconds = 90 }
        phone.settingsChanged()
        let changed = try WatchPayloadCodec.decodePhoneContext(WatchPayloadCodec.encode(try #require(await contexts.next())))
        #expect(changed.staleAfterSeconds == 90)
        #expect(changed.zones == [storedZone] && changed.ack == ack)
        #expect(changed.configVersion > initial.configVersion)

        // The real zone still drives zone sleep on the watch.
        var policy = WatchTrackingPolicy(staleAfter: 300)
        _ = policy.handle(.configure(staleAfter: TimeInterval(changed.staleAfterSeconds)), at: changed.heartbeatAt)
        #expect(policy.staleAfter == 90)
        _ = policy.handle(.heartbeat, at: changed.heartbeatAt)
        _ = policy.handle(.arm, at: changed.heartbeatAt)
        var sleep = ZoneSleepTracker()
        let zones = ZoneSet(circles: changed.zones)
        #expect(sleep.update(coordinate: storedZone.centre, accuracy: 10, zones: zones) == .enter(storedZone))
    }

    /// DEC-055: the launch context carries the zones only after the launch restore, never the empty list of a
    /// store that has not been restored yet.
    @Test func contextIsNotPublishedBeforeTheZoneRestore() async throws {
        let zone = Zone(id: UUID(), name: "Z", circle: ZoneCircle(centre: Coordinate(latitude: 1, longitude: 1), radiusMetres: 200))
        let restore = RestoreLatch()
        let sentCount = SentCount()
        let (sent, input) = AsyncStream<PhoneContext>.makeStream()
        var contexts = sent.makeAsyncIterator()
        let phone = ContextPublisher(
            zoneStore: RestoredZones(after: [zone]), settings: settings(),
            restored: { await restore.wait() },
            send: { context in
                sentCount.add()
                input.yield(context)
            })
        defer { phone.stop(); input.finish() }
        phone.launch(ack: nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await restore.waiting)
        #expect(sentCount.value == 0)
        await restore.open()
        let first = try #require(await contexts.next())
        #expect(first.zones == [zone.circle])
    }

    @Test func keepsPhaseOutOfTheContext() throws {
        let settings = settings()
        let live = LivePilotContext(store: settings)
        let zone = ZoneCircle(centre: Coordinate(latitude: 0, longitude: 0), radiusMetres: 100)
        let context = PhoneContext(
            heartbeatAt: Date(), zones: [zone], staleAfterSeconds: 30, configVersion: 1, ack: nil)
        let before = live.rebuild(context)
        settings.update { $0.phase = 3 }
        let after = live.rebuild(context)
        #expect(after.zones == [zone] && after.configVersion == before.configVersion)
        let json = try #require(JSONSerialization.jsonObject(with: WatchPayloadCodec.encode(after)) as? [String: Any])
        #expect(json["phase"] == nil)
        #expect(Set(json.keys) == ["schema", "heartbeat_at", "zones", "mode", "stale_after_s", "config_version", "ack"])
    }

    /// A zone edit raises the version in the publisher; a relaunch must not send a lower or repeated one.
    @Test func configVersionNeverGoesBackwardsAcrossLaunches() throws {
        let defaults = try #require(UserDefaults(suiteName: "pilot-tests-\(UUID().uuidString)"))
        let zone = ZoneCircle(centre: Coordinate(latitude: 0, longitude: 0), radiusMetres: 100)
        func context(_ zones: [ZoneCircle]) -> PhoneContext {
            PhoneContext(heartbeatAt: Date(), zones: zones, staleAfterSeconds: 300, configVersion: 1, ack: nil)
        }
        let first = LivePilotContext(store: PilotSettingsStore(defaults: defaults))
        let initial = first.rebuild(context([]))
        let edited = first.rebuild(context([zone]))
        #expect(edited.configVersion > initial.configVersion)

        let relaunchedStore = PilotSettingsStore(defaults: defaults)
        let relaunched = LivePilotContext(store: relaunchedStore)
        #expect(relaunched.rebuild(context([zone])).configVersion == edited.configVersion)
        relaunchedStore.update { $0.staleAfterSeconds = 120 }
        let switched = relaunched.rebuild(context([zone]))
        #expect(switched.staleAfterSeconds == 120 && switched.configVersion > edited.configVersion)
    }

    @Test func failedSendRetriesWithLiveSettingsAndLatestAcknowledgement() async throws {
        let settings = settings()
        let (sent, input) = AsyncStream<PhoneContext>.makeStream()
        var contexts = sent.makeAsyncIterator()
        let transport = PilotSendStub(sent: input)
        let phone = ContextPublisher(zoneStore: PilotZones(), settings: settings) { context in
            try await transport.send(context)
        }
        defer { phone.stop(); input.finish() }
        await #expect(throws: ScriptedFailure.self) { _ = try await phone.publisher.publish() }
        let first = try #require(await contexts.next())
        settings.update { $0.staleAfterSeconds = 120 }
        let ack = WatchAck(installID: UUID(), ackedSeq: 9)
        _ = try await phone.publisher.setAck(ack)
        let retry = try #require(await contexts.next())
        #expect(retry.staleAfterSeconds == 120 && retry.configVersion > first.configVersion && retry.ack == ack)
    }
}
