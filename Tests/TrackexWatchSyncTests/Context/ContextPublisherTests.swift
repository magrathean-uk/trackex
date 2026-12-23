import Foundation
import Testing
import TrackexCore
@testable import TrackexWatchSync

private struct NoZones: ZoneStoring {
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

/// Zones the test edits; `updates()` yields its first value (a snapshot the test chooses) only when the test says.
private final class GatedZones: ZoneStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Zone]
    private var continuation: AsyncStream<[Zone]>.Continuation?

    init(_ zones: [Zone]) { stored = zones }

    var isSubscribed: Bool { lock.withLock { continuation != nil } }
    func set(_ zones: [Zone]) { lock.withLock { stored = zones } }
    func emit(_ zones: [Zone]) { _ = lock.withLock { continuation }?.yield(zones) }

    func zones() async throws -> [Zone] { lock.withLock { stored } }
    func save(_ zone: Zone) async throws {}
    func remove(id: UUID) async throws {}
    func updates() -> AsyncStream<[Zone]> {
        let (stream, input) = AsyncStream<[Zone]>.makeStream()
        lock.withLock { continuation = input }
        return stream
    }
}

private final class SentLog: @unchecked Sendable {
    private let lock = NSLock()
    private var contexts: [PhoneContext] = []

    var all: [PhoneContext] { lock.withLock { contexts } }
    func add(_ context: PhoneContext) { lock.withLock { contexts.append(context) } }
}

/// Waits on a condition with a time deadline, not a yield count.
private func waitUntil(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(5)
    while !(await condition()) {
        guard ContinuousClock.now < deadline else {
            Issue.record("condition not met in time")
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private func testZone(_ lat: Double) -> Zone {
    Zone(id: UUID(), name: "Z\(lat)", circle: ZoneCircle(centre: Coordinate(latitude: lat, longitude: 1), radiusMetres: 200))
}

private actor FailingOnceSend {
    let sent: AsyncStream<PhoneContext>.Continuation
    private var failNext = true

    init(sent: AsyncStream<PhoneContext>.Continuation) { self.sent = sent }

    func send(_ context: PhoneContext) throws {
        sent.yield(context)
        if failNext { failNext = false; throw ScriptedFailure() }
    }
}

/// The phone's context as the app sends it: the zones, the settings and the acknowledgement together.
@Suite(.timeLimit(.minutes(1))) struct ContextPublisherTests {
    private func settings() -> HeartbeatSettingsStore {
        HeartbeatSettingsStore(defaults: UserDefaults(suiteName: "context-publisher-tests-\(UUID().uuidString)")!)
    }

    @Test func diagnosticsEditsRebuildTheWholeContextWithoutRelaunch() async throws {
        let settings = settings()
        let (sent, input) = AsyncStream<PhoneContext>.makeStream()
        var contexts = sent.makeAsyncIterator()
        let phone = ContextPublisher(zoneStore: NoZones(), settings: settings) { input.yield($0) }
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
        // Waits for the launch to reach the restore, however late its task starts.
        try await waitUntil { await restore.waiting }
        #expect(sentCount.value == 0)
        await restore.open()
        let first = try #require(await contexts.next())
        #expect(first.zones == [zone.circle])
    }

    /// Issue 46 remainder: the observation's first value saw both zones, the receiver's launch then published the
    /// deletion, and only then did the observation submit its first value. The removed zone must not come back.
    @Test func theObservationsFirstValueDoesNotRestoreAZoneTheReceiverLaunchRemoved() async throws {
        let home = testZone(1), work = testZone(2)
        let store = GatedZones([home, work])
        let sent = SentLog()
        let phone = ContextPublisher(zoneStore: store, settings: settings()) { sent.add($0) }
        defer { phone.stop() }
        let ack = WatchAck(installID: UUID(), ackedSeq: 4)
        phone.launch(ack: ack)
        try await waitUntil { store.isSubscribed }

        store.set([home])
        let asOf = await phone.publisher.zonesGeneration
        _ = try await phone.publisher.launch(zones: try await store.zones().map(\.circle), zonesAsOf: asOf)
        store.emit([home, work])

        try await waitUntil { sent.all.contains { $0.ack == ack } }
        #expect(sent.all.filter { $0.ack == ack }.allSatisfy { $0.zones == [home.circle] })
        #expect(try await phone.publisher.publish().zones == [home.circle])
    }

    /// The other order: the receiver's launch read the zones before one was added and published first; the
    /// observation's first value (read after the addition) is dropped by the generation check, so the store is read
    /// again and the added zone still reaches the watch.
    @Test func aDroppedFirstValueThatWasNewerStillPublishesTheAddedZone() async throws {
        let home = testZone(1), work = testZone(2)
        let store = GatedZones([home])
        let sent = SentLog()
        let phone = ContextPublisher(zoneStore: store, settings: settings()) { sent.add($0) }
        defer { phone.stop() }
        let ack = WatchAck(installID: UUID(), ackedSeq: 4)
        phone.launch(ack: ack)
        try await waitUntil { store.isSubscribed }

        let asOf = await phone.publisher.zonesGeneration
        let stale = try await store.zones().map(\.circle)
        store.set([home, work])
        _ = try await phone.publisher.launch(zones: stale, zonesAsOf: asOf)
        store.emit([home, work])

        try await waitUntil { await phone.publisher.current().zones == [home.circle, work.circle] }
        #expect(try await phone.publisher.publish().zones == [home.circle, work.circle])
        #expect(sent.all.last?.ack == ack)
    }

    /// A zone edit raises the version in the publisher; a relaunch must not send a lower or repeated one.
    @Test func configVersionNeverGoesBackwardsAcrossLaunches() throws {
        let defaults = try #require(UserDefaults(suiteName: "context-publisher-tests-\(UUID().uuidString)"))
        let zone = ZoneCircle(centre: Coordinate(latitude: 0, longitude: 0), radiusMetres: 100)
        func context(_ zones: [ZoneCircle]) -> PhoneContext {
            PhoneContext(heartbeatAt: Date(), zones: zones, staleAfterSeconds: 300, configVersion: 1, ack: nil)
        }
        let first = LivePhoneContext(store: HeartbeatSettingsStore(defaults: defaults))
        let initial = first.rebuild(context([]))
        let edited = first.rebuild(context([zone]))
        #expect(edited.configVersion > initial.configVersion)

        let relaunchedStore = HeartbeatSettingsStore(defaults: defaults)
        let relaunched = LivePhoneContext(store: relaunchedStore)
        #expect(relaunched.rebuild(context([zone])).configVersion == edited.configVersion)
        relaunchedStore.update { $0.staleAfterSeconds = 120 }
        let switched = relaunched.rebuild(context([zone]))
        #expect(switched.staleAfterSeconds == 120 && switched.configVersion > edited.configVersion)
    }

    @Test func failedSendRetriesWithLiveSettingsAndLatestAcknowledgement() async throws {
        let settings = settings()
        let (sent, input) = AsyncStream<PhoneContext>.makeStream()
        var contexts = sent.makeAsyncIterator()
        let transport = FailingOnceSend(sent: input)
        let phone = ContextPublisher(zoneStore: NoZones(), settings: settings) { context in
            try await transport.send(context)
        }
        defer { phone.stop(); input.finish() }
        // The zones are set first: until they were, the publisher refuses to send anything.
        await #expect(throws: ScriptedFailure.self) { _ = try await phone.publisher.setZones([]) }
        let first = try #require(await contexts.next())
        settings.update { $0.staleAfterSeconds = 120 }
        let ack = WatchAck(installID: UUID(), ackedSeq: 9)
        _ = try await phone.publisher.setAck(ack)
        let retry = try #require(await contexts.next())
        #expect(retry.staleAfterSeconds == 120 && retry.configVersion > first.configVersion && retry.ack == ack)
    }
}
