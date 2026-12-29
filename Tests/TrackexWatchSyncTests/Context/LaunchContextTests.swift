import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexStore
@testable import TrackexWatchSync

/// WatchConnectivity as the phone's link uses it: before the activation a context is held (or refused, as when holding
/// is not possible), and the held one goes out with the activation.
private final class SessionLink: Sendable {
    private struct State {
        var active = false
        var holds = true
        var held: PhoneContext?
        var attempts = 0
        var sent: [PhoneContext] = []
        var failNext = false
    }
    private let state = Mutex(State())

    init(holds: Bool = true) { state.withLock { $0.holds = holds } }

    var attempts: Int { state.withLock { $0.attempts } }
    var sent: [PhoneContext] { state.withLock { $0.sent } }
    func failNextSend() { state.withLock { $0.failNext = true } }

    func send(_ context: PhoneContext) throws {
        try state.withLock { state in
            state.attempts += 1
            if state.failNext {
                state.failNext = false
                throw ScriptedFailure()
            }
            if state.active {
                state.sent.append(context)
            } else if state.holds {
                state.held = context
            } else {
                throw ScriptedFailure()
            }
        }
    }

    /// True when a held context went out.
    func activate() -> Bool {
        state.withLock { state in
            state.active = true
            defer { state.held = nil }
            if let held = state.held { state.sent.append(held) }
            return state.held != nil
        }
    }
}

/// Zones whose observation yields the stored set and then every edit.
private final class LiveZones: ZoneStoring, Sendable {
    private let stored: Mutex<[Zone]>
    private let input = Mutex<AsyncStream<[Zone]>.Continuation?>(nil)

    init(_ zones: [Zone]) { stored = Mutex(zones) }

    var isObserved: Bool { input.withLock { $0 != nil } }
    func edit(_ zones: [Zone]) {
        stored.withLock { $0 = zones }
        _ = input.withLock { $0 }?.yield(zones)
    }
    func zones() async throws -> [Zone] { stored.withLock { $0 } }
    func save(_ zone: Zone) async throws {}
    func remove(id: UUID) async throws {}
    func updates() -> AsyncStream<[Zone]> {
        let (stream, continuation) = AsyncStream<[Zone]>.makeStream()
        continuation.yield(stored.withLock { $0 })
        input.withLock { $0 = continuation }
        return stream
    }
}

/// The phone's launch as `WatchRuntime.start` puts it together.
private struct PhoneLaunch {
    let link: SessionLink
    let zones: LiveZones
    let launch = LaunchContext()
    let context: ContextPublisher
    let receiver: PhoneWatchReceiver
    private let settle: AsyncStream<Never>.Continuation
    private let settled: Task<Void, Never>

    init(link: SessionLink, zones: LiveZones, install: UUID? = nil) throws {
        self.link = link
        self.zones = zones
        let (gate, settle) = AsyncStream<Never>.makeStream()
        let settled = Task { for await _ in gate {} }
        (self.settle, self.settled) = (settle, settled)
        let launch = launch
        let defaults = try #require(UserDefaults(suiteName: "launch-\(UUID().uuidString)"))
        context = ContextPublisher(
            zoneStore: zones, settings: HeartbeatSettingsStore(defaults: defaults),
            restored: {
                await settled.value
                await launch.ended()
            },
            send: { try launch.send($0) { try link.send($0) } })
        let installs = MemoryInstallStore()
        if let install { installs.save(install) }
        receiver = PhoneWatchReceiver(
            sink: try PhoneStore.inMemory().pointSink, publisher: context.publisher, installs: installs)
    }

    func start() -> Task<Void, Never> {
        let (launch, receiver, publisher, settled, zones) = (launch, receiver, context.publisher, settled, zones)
        let run = Task {
            await settled.value
            await launch.own(receiver, publisher: publisher, zones: { try? await zones.zones().map(\.circle) })
        }
        context.launch(ack: nil, unless: launch.isOut)
        return run
    }

    func settleZones() { settle.finish() }

    /// `settled` false: activated before the zones are, and the resend is left to `start`'s own paths.
    func activate(settled waits: Bool = true) -> Task<Void, Never> {
        let (launch, receiver, publisher, settled, zones) = (launch, receiver, context.publisher, settled, zones)
        launch.activated(heldSent: link.activate())
        guard waits else { return Task {} }
        return Task {
            await settled.value
            await launch.resend(receiver, publisher: publisher, zones: { try? await zones.zones().map(\.circle) })
        }
    }

    func stop(_ run: Task<Void, Never>) async {
        context.stop()
        receiver.finishInbox()
        await run.value
    }

    /// The observation has published or left out its first value once an edit is sent.
    func editGoesOut(_ zone: Zone) async throws {
        try await until { zones.isObserved }
        zones.edit([zone])
        try await until { link.sent.last?.zones == [zone.circle] }
    }

    func until(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition(), "timed out")
    }
}

@Suite struct LaunchContextTests {
    private static func zone(_ latitude: Double) -> Zone {
        Zone(id: UUID(), name: "Zone", circle: ZoneCircle(centre: Coordinate(latitude: latitude, longitude: 20), radiusMetres: 150))
    }
    private let first = zone(10), edited = zone(11)

    /// The activation before the zones are restored, and after the first context was made.
    @Test(arguments: [true, false])
    func aColdStartPublishesOneContextWithTheZonesAndTheAcknowledgement(activeFirst: Bool) async throws {
        let install = UUID()
        let phone = try PhoneLaunch(link: SessionLink(), zones: LiveZones([first]), install: install)
        var activation: Task<Void, Never>?
        if activeFirst { activation = phone.activate() }
        let run = phone.start()
        phone.settleZones()
        try await phone.until { phone.link.attempts > 0 }
        if !activeFirst { activation = phone.activate() }
        await activation?.value

        // An edit goes out on its own, after everything the launch had to say.
        try await phone.editGoesOut(edited)
        #expect(phone.link.attempts == 2, "one for the launch, one for the edit")
        #expect(phone.link.sent.map(\.zones) == [[first.circle], [edited.circle]])
        #expect(phone.link.sent.allSatisfy { $0.ack == WatchAck(installID: install, ackedSeq: 0) })
        await phone.stop(run)
    }

    /// Nothing can be sent or held yet: the activation makes that good, once.
    @Test func theActivationRetriesAContextThatCouldNotBeSent() async throws {
        let phone = try PhoneLaunch(link: SessionLink(holds: false), zones: LiveZones([first]))
        let run = phone.start()
        phone.settleZones()
        // The owner's send and the observation's, which retries it.
        try await phone.until { phone.link.attempts == 2 }
        #expect(phone.link.sent.isEmpty)
        await phone.activate().value
        #expect(phone.link.sent.map(\.zones) == [[first.circle]])
        try await phone.editGoesOut(edited)
        #expect(phone.link.attempts == 4)
        await phone.stop(run)
    }

    /// The session is active and refuses one context for a moment: the observation sends it again at once.
    @Test func aPassingErrorIsMadeGoodWithoutWaitingForAHeartbeat() async throws {
        let phone = try PhoneLaunch(link: SessionLink(), zones: LiveZones([first]))
        await phone.activate(settled: false).value
        phone.link.failNextSend()
        let run = phone.start()
        phone.settleZones()
        try await phone.until { phone.link.sent.count == 1 }
        try await phone.editGoesOut(edited)
        #expect(phone.link.attempts == 3, "refused, sent, and the edit")
        await phone.stop(run)
    }

    /// Two launch paths at the same moment: the second waits for the first one's send and then has nothing to add.
    @Test func launchPathsAtTheSameTimeSendOnce() async throws {
        for _ in 0..<50 {
            let link = SessionLink(), launch = LaunchContext()
            launch.activated(heldSent: link.activate())
            let publisher = PhoneContextPublisher(send: { context in
                await Task.yield()
                try launch.send(context) { try link.send($0) }
            })
            let zones = [first.circle]
            await withTaskGroup { group in
                for _ in 0..<4 { group.addTask { _ = try? await publisher.launch(zones: zones, unless: launch.isOut) } }
            }
            #expect(link.attempts == 1)
        }
    }

    /// Another watch was paired: the session is activated again and has nothing yet.
    @Test func everyFurtherActivationGetsTheWholeContext() async throws {
        let phone = try PhoneLaunch(link: SessionLink(), zones: LiveZones([first]))
        let run = phone.start()
        phone.settleZones()
        await phone.activate().value
        try await phone.until { phone.link.sent.count == 1 }
        await phone.activate().value
        #expect(phone.link.sent.map(\.zones) == [[first.circle], [first.circle]])
        await phone.stop(run)
    }

    /// The zones changed while the first context was on its way: the edit is never left out.
    @Test func anEditDuringTheLaunchWins() async throws {
        let phone = try PhoneLaunch(link: SessionLink(), zones: LiveZones([first]))
        _ = phone.activate()
        let run = phone.start()
        phone.settleZones()
        phone.zones.edit([edited])
        try await phone.until { phone.link.sent.last?.zones == [edited.circle] }
        try await Task.sleep(for: .milliseconds(50))
        #expect(phone.link.sent.last?.zones == [edited.circle])
        await phone.stop(run)
    }

    @Test func onlyTheSameContentsInTheSameSessionAreLeftOut() throws {
        let launch = LaunchContext()
        func context(_ zone: Zone, ack: Int? = nil, version: Int = 1) -> PhoneContext {
            PhoneContext(
                heartbeatAt: Date(), zones: [zone.circle], staleAfterSeconds: 300, configVersion: version,
                ack: ack.map { WatchAck(installID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, ackedSeq: $0) })
        }
        #expect(!launch.isOut(context(first)))
        try launch.send(context(first)) { _ in }
        #expect(launch.isOut(context(first, version: 7)))
        #expect(!launch.isOut(context(edited)) && !launch.isOut(context(first, ack: 3)))
        launch.activated(heldSent: true)
        #expect(launch.isOut(context(first)))
        launch.activated()
        #expect(!launch.isOut(context(first)))
        #expect(throws: ScriptedFailure.self) { try launch.send(context(first, ack: 3)) { _ in throw ScriptedFailure() } }
        #expect(!launch.isOut(context(first, ack: 3)))
    }
}
