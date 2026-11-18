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
        let zone = ZoneCircle(centre: Coordinate(latitude: 0, longitude: 0), radiusMetres: 150)
        let storedZone = ZoneCircle(centre: Coordinate(latitude: 1, longitude: 1), radiusMetres: 200)
        let ack = WatchAck(installID: UUID(), ackedSeq: 7)
        _ = try await phone.publisher.launch(zones: [storedZone], ack: ack)
        let initial = try #require(await contexts.next())
        settings.update { $0.mode = .b; $0.staleAfterSeconds = 90; $0.testZone = zone }
        phone.settingsChanged()
        let changed = try WatchPayloadCodec.decodePhoneContext(WatchPayloadCodec.encode(try #require(await contexts.next())))
        #expect(changed.mode == .b && changed.staleAfterSeconds == 90)
        #expect(changed.zones == [storedZone, zone] && changed.ack == ack)
        #expect(changed.configVersion > initial.configVersion)

        var policy = WatchTrackingPolicy(mode: .a, staleAfter: 300)
        var version: Int?
        _ = WatchPilotConfiguration.apply(changed, policy: &policy, appliedVersion: &version)
        #expect(policy.mode == .b && policy.staleAfter == 90 && version == changed.configVersion)
        _ = policy.handle(.startPressed, at: changed.heartbeatAt)
        var sleep = ZoneSleepTracker()
        let zones = ZoneSet(circles: changed.zones)
        #expect(sleep.update(coordinate: zone.centre, accuracy: 10, zones: zones) == .enter(zone))
        _ = policy.handle(.enteredZone, at: changed.heartbeatAt)
        #expect(policy.locationDemand == .sleeping)

        settings.update { $0.testZone = nil }
        phone.settingsChanged()
        let cleared = try #require(await contexts.next())
        #expect(cleared.zones == [storedZone] && cleared.configVersion > changed.configVersion)
        #expect(cleared.ack == ack && cleared.mode == .b)
        #expect(sleep.zonesChanged(ZoneSet(circles: cleared.zones)) == .exit(zone))
        _ = policy.handle(.leftZone, at: cleared.heartbeatAt)
        #expect(policy.locationDemand == .full)
    }

    @Test func unchangedVersionKeepsTheWatchModeButNewVersionOverridesIt() {
        var policy = WatchTrackingPolicy(mode: .b, staleAfter: 300)
        var version: Int? = 2
        let replay = PhoneContext(
            heartbeatAt: Date(), zones: [], mode: .a, staleAfterSeconds: 90, configVersion: 2, ack: nil)
        _ = WatchPilotConfiguration.apply(replay, policy: &policy, appliedVersion: &version)
        #expect(policy.mode == .b && policy.staleAfter == 90)
        let newer = PhoneContext(
            heartbeatAt: Date(), zones: [], mode: .a, staleAfterSeconds: 90, configVersion: 3, ack: nil)
        _ = WatchPilotConfiguration.apply(newer, policy: &policy, appliedVersion: &version)
        #expect(policy.mode == .a && version == 3)
    }

    @Test func deduplicatesTheTestZoneAndKeepsPhaseOutOfTheContext() throws {
        let settings = settings()
        let live = LivePilotContext(store: settings)
        let zone = ZoneCircle(centre: Coordinate(latitude: 0, longitude: 0), radiusMetres: 100)
        settings.update { $0.testZone = zone }
        let context = PhoneContext(
            heartbeatAt: Date(), zones: [zone], mode: .b, staleAfterSeconds: 30, configVersion: 1, ack: nil)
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
            PhoneContext(heartbeatAt: Date(), zones: zones, mode: .a, staleAfterSeconds: 300, configVersion: 1, ack: nil)
        }
        let first = LivePilotContext(store: PilotSettingsStore(defaults: defaults))
        let initial = first.rebuild(context([]))
        let edited = first.rebuild(context([zone]))
        #expect(edited.configVersion > initial.configVersion)

        let relaunchedStore = PilotSettingsStore(defaults: defaults)
        let relaunched = LivePilotContext(store: relaunchedStore)
        #expect(relaunched.rebuild(context([zone])).configVersion == edited.configVersion)
        relaunchedStore.update { $0.mode = .b }
        let switched = relaunched.rebuild(context([zone]))
        #expect(switched.mode == .b && switched.configVersion > edited.configVersion)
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
        settings.update { $0.mode = .b }
        let ack = WatchAck(installID: UUID(), ackedSeq: 9)
        _ = try await phone.publisher.setAck(ack)
        let retry = try #require(await contexts.next())
        #expect(retry.mode == .b && retry.configVersion > first.configVersion && retry.ack == ack)
    }
}
