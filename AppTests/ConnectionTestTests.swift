import Foundation
import Testing
import TrackexCore
import TrackexImport
@testable import Trackex

/// A hub whose days read answers from a script (one entry per read; the last repeats): nil is success.
/// Everything else fails as not paired.
private final class ReadScriptHub: HubAPI, @unchecked Sendable {
    private let lock = NSLock()
    private var script: [HubError?]
    private var reads = 0
    let state: PairingState
    /// With one, a days read bound to no position (or another) is refused, as a hub with managed recovery does.
    private let managed: HubRecoveryPosition?
    /// Thrown by every days read: an error that is not the hub client's.
    private let other: (any Error)?

    init(
        _ script: [HubError?], host: String = "hub.example", paired: Bool = true, managed: HubRecoveryPosition? = nil,
        other: (any Error)? = nil
    ) {
        self.script = script
        self.managed = managed
        self.other = other
        state = !paired ? .unpaired : .paired(HubCredential(
            hubURL: URL(string: "https://\(host):8443")!, tlsPin: String(repeating: "a", count: 64), deviceID: UUID(),
            expiresAt: Date(timeIntervalSince1970: 1_900_000_000)))
    }

    var readCount: Int { lock.withLock { reads } }

    func pairingState() async -> PairingState { state }
    func historyStatus() async throws -> HubHistoryStatus { managed.map { HubHistoryStatus.managed($0) } ?? .legacy }
    func days(from start: LocalDay, to end: LocalDay, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<DaysPage> {
        if let other { throw other }
        if let managed, HubRecoveryRead.position != managed {
            throw HubError.server(status: 503, code: "history_unavailable")
        }
        let outcome = lock.withLock {
            defer { reads += 1 }
            return script[min(reads, script.count - 1)]
        }
        if let outcome { throw outcome }
        return .fresh(DaysPage(days: [], cursor: nil), etag: nil)
    }

    func pair(_ invitation: HubInvitation, deviceName: String) async throws -> HubCredential { throw HubError.notPaired }
    func rotate() async throws -> HubCredential { throw HubError.notPaired }
    func revoke() async throws { throw HubError.notPaired }
    func ingest(_ points: [Point], identity: UploadIdentity) async throws { throw HubError.notPaired }
    func day(_ date: LocalDay, cursor: String?, ifNoneMatch: String?) async throws -> HubResult<DayDetailPage> {
        throw HubError.notPaired
    }
    func tracks(period: TrackPeriod, level: Int, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<TracksPage> { throw HubError.notPaired }
    func deleteDay(_ date: LocalDay) async throws -> Int { throw HubError.notPaired }
    func deleteArea(_ circle: ZoneCircle) async throws -> Int { throw HubError.notPaired }
    func deleteKeys(source: PointSource, run: String, timestamps: [Date]) async throws -> DeleteKeysReply {
        throw HubError.notPaired
    }
}

@Suite @MainActor struct ConnectionTestTests {
    private func test(
        _ hub: ReadScriptHub, denied: Bool = false, probed: Locked<Int> = Locked(0)
    ) -> ConnectionTest {
        ConnectionTest(
            hub: hub, retry: .init(attempts: 2, delay: .zero), pace: .zero,
            localNetworkDenied: { probed.mutate { $0 += 1 }; return denied }, sleep: { _ in })
    }

    @Test func everyCheckPassesInOrderOnASuccessfulRead() async {
        let hub = ReadScriptHub([nil])
        // Each of the pace's sleeps records what is on screen while it lasts.
        let screen = RevealRecorder()
        let run = ConnectionTest(
            hub: hub, retry: .init(attempts: 2, delay: .zero), pace: .milliseconds(1),
            localNetworkDenied: { false }, sleep: { _ in await screen.record() })
        screen.run = run
        #expect(run.phase == .idle)
        await run.run()
        #expect(screen.seen == [[.passed, .running, .pending], [.passed, .passed, .running]])
        #expect(run.states == [.passed, .passed, .passed] && run.phase == .passed && run.failure == nil)
        #expect(hub.readCount == 1 && run.hubHost == "hub.example")
    }

    @Test func eachErrorMapsToItsCauseAndTheCheckItBelongsTo() {
        let rejected = HubError.rejected(status: 400, code: "invalid_query", message: "bad")
        let cases: [(HubError, ConnectionFailure)] = [
            (.unreachable, .hubUnreachable),
            (.pinMismatch, .pinMismatch),
            (.unauthorized, .pairingRejected),
            (.notPaired, .pairingRejected),
            (.rejected(status: 401, code: "unauthorized", message: ""), .pairingRejected),
            (rejected, .historyUnreadable),
            (.server(status: 503, code: nil), .historyUnreadable),
            (.malformedReply, .historyUnreadable)
        ]
        for (error, failure) in cases {
            #expect(ConnectionTest.classify(error) == failure, "\(error)")
        }
        #expect(ConnectionFailure.hubUnreachable.check == .reachable && ConnectionFailure.localNetworkDenied.check == .reachable)
        #expect(ConnectionFailure.pinMismatch.check == .reachable && ConnectionFailure.pairingRejected.check == .accepted)
        #expect(ConnectionFailure.historyUnreadable.check == .readable)
        #expect(ConnectionTest.classify(URLError(.badServerResponse)) == .notCompleted)
    }

    @Test func aFailureStopsAtItsCheckAndLeavesTheLaterOnesWaiting() async {
        let reachable = test(ReadScriptHub([.pinMismatch]))
        await reachable.run()
        #expect(reachable.states == [.failed(.pinMismatch), .pending, .pending] && reachable.phase == .failed(.pinMismatch))

        let accepted = test(ReadScriptHub([.unauthorized]))
        await accepted.run()
        #expect(accepted.states == [.passed, .failed(.pairingRejected), .pending])

        let readable = test(ReadScriptHub([.malformedReply]))
        await readable.run()
        #expect(readable.states == [.passed, .passed, .failed(.historyUnreadable)])
    }

    /// A tick needs evidence: an error that says nothing about an earlier check leaves it "Not checked".
    @Test func anEarlierCheckTheErrorDoesNotProveIsNotTicked() async {
        let expired = test(ReadScriptHub([.unauthorized], paired: false))
        await expired.run()
        #expect(expired.states == [.notChecked, .failed(.pairingRejected), .pending])

        let unpaired = test(ReadScriptHub([.notPaired]))
        await unpaired.run()
        #expect(unpaired.states == [.notChecked, .failed(.pairingRejected), .pending])

        let broken = test(ReadScriptHub([.server(status: 500, code: nil)]))
        await broken.run()
        #expect(broken.states == [.passed, .notChecked, .failed(.historyUnreadable)])

        let local = test(ReadScriptHub([nil], other: CocoaError(.fileReadUnknown)))
        await local.run()
        #expect(local.states == [.notChecked, .notChecked, .failed(.notCompleted)])
        #expect(local.phase == .failed(.notCompleted))
    }

    @Test func aHubWithManagedRecoveryIsReadAtItsPosition() async {
        let position = HubRecoveryPosition(identity: "synthetic", generation: 1, revision: 2)
        let healthy = test(ReadScriptHub([nil], managed: position))
        await healthy.run()
        #expect(healthy.phase == .passed)

        let refused = test(ReadScriptHub([.unauthorized], managed: position))
        await refused.run()
        #expect(refused.failure == .pairingRejected, "the second read's own error is reported")

        // Held, and the hub reports no position to read at.
        let held = test(ReadScriptHub([.server(status: 503, code: "history_unavailable")]))
        await held.run()
        #expect(held.failure == .historyUnreadable)
    }

    @Test func aTransientErrorIsTriedOnceMoreAndAnAnswerIsNot() async {
        let flaky = ReadScriptHub([.unreachable, nil])
        let recovered = test(flaky)
        await recovered.run()
        #expect(recovered.phase == .passed && flaky.readCount == 2)

        let down = ReadScriptHub([.unreachable])
        let unreachable = test(down)
        await unreachable.run()
        #expect(unreachable.failure == .hubUnreachable && down.readCount == 2)

        let busy = ReadScriptHub([.server(status: 503, code: nil), nil])
        let retried = test(busy)
        await retried.run()
        #expect(retried.phase == .passed && busy.readCount == 2)

        for error in [HubError.pinMismatch, .unauthorized, .rejected(status: 400, code: "x", message: "")] {
            let answered = ReadScriptHub([error, nil])
            await test(answered).run()
            #expect(answered.readCount == 1, "\(error) must not be retried")
        }
    }

    @Test func tryingAgainRerunsFromTheStartAndClearsTheFailure() async {
        let hub = ReadScriptHub([.unreachable, .unreachable, nil])
        let run = test(hub)
        await run.run()
        #expect(run.failure == .hubUnreachable)
        await run.run()
        #expect(run.phase == .passed && run.states == [.passed, .passed, .passed])
    }

    @Test func aLocalNetworkDenialIsAskedOnlyForAnUnreachableHubOnTheLocalNetwork() async {
        let asked = Locked(0)
        let local = test(ReadScriptHub([.unreachable], host: "192.168.1.20"), denied: true, probed: asked)
        await local.run()
        #expect(local.failure == .localNetworkDenied && local.hubIsLocal && asked.value == 1)

        // Asked, but the platform did not report a denial: a sleeping hub.
        let quiet = test(ReadScriptHub([.unreachable], host: "hub.local"), denied: false, probed: asked)
        await quiet.run()
        #expect(quiet.failure == .hubUnreachable && asked.value == 2)

        // A public or tunnel-free host is never subject to Local Network access, so the probe is not asked.
        let far = test(ReadScriptHub([.unreachable], host: "hub.example"), denied: true, probed: asked)
        await far.run()
        #expect(far.failure == .hubUnreachable && !far.hubIsLocal && asked.value == 2)

        // Another failure on a local host is not a denial either.
        let refused = test(ReadScriptHub([.unauthorized], host: "192.168.1.20"), denied: true, probed: asked)
        await refused.run()
        #expect(refused.failure == .pairingRejected && asked.value == 2)
    }

    @Test func localNetworkHostsAreTheLanOnes() {
        for host in ["192.168.0.5", "10.0.0.2", "172.16.4.1", "172.31.255.1", "169.254.1.1", "hub.local", "nas", "[fd12::1]", "fe80::1"] {
            #expect(ConnectionTest.isLocalNetworkHost(host), "\(host)")
        }
        for host in ["hub.example", "172.32.0.1", "100.64.0.2", "8.8.8.8", "2001:db8::1", "192.169.0.1"] {
            #expect(!ConnectionTest.isLocalNetworkHost(host), "\(host)")
        }
    }

    @Test func onlyAMismatchOrALostPairingOffersNothingButANewPairing() {
        let newPairing: [ConnectionFailure] = [.pinMismatch, .pairingRejected]
        for failure in [ConnectionFailure.hubUnreachable, .localNetworkDenied, .pinMismatch, .pairingRejected, .historyUnreadable] {
            #expect(failure.needsNewPairing == newPairing.contains(failure))
        }
        #expect(ConnectionFailure.localNetworkDenied.title == "Local Network is off")
        #expect(ConnectionFailure.hubUnreachable.message(hubIsLocal: true).contains("Local Network")
            && !ConnectionFailure.hubUnreachable.message(hubIsLocal: false).contains("Local Network"))
    }

    @Test func aCancelledRunPutsTheChecksBackToWaiting() async {
        let hub = ReadScriptHub([.unreachable])
        let run = ConnectionTest(
            hub: hub, retry: .init(attempts: 2, delay: .zero), pace: .zero,
            localNetworkDenied: { false }, sleep: { _ in throw CancellationError() })
        let task = Task { await run.run() }
        task.cancel()
        await task.value
        #expect(run.states == [.pending, .pending, .pending] && run.phase == .idle)
    }

    /// #162: a cancel while a check is being revealed (the pace's sleep running) puts every check back to waiting
    /// and leaves the run idle, so a late reveal never shows a result for a run that was stopped.
    @Test func aCancelDuringTheRevealPutsTheChecksBackToWaiting() async {
        let gate = RevealGate()
        let run = ConnectionTest(
            hub: ReadScriptHub([nil]), retry: .init(attempts: 1, delay: .zero), pace: .milliseconds(1),
            localNetworkDenied: { false }, sleep: { _ in await gate.enter() })
        let task = Task { await run.run() }
        await gate.entered()
        task.cancel()
        await gate.release()
        await task.value
        #expect(run.states == [.pending, .pending, .pending] && run.phase == .idle)
    }
}

/// The checks as they stand at each sleep of a run.
@MainActor
private final class RevealRecorder {
    weak var run: ConnectionTest?
    private(set) var seen: [[ConnectionCheckState]] = []

    func record() { seen.append(run?.states ?? []) }
}

/// A sleep that waits in the reveal until the test cancels the run, then returns.
private actor RevealGate {
    private var inside: CheckedContinuation<Void, Never>?
    private var waiting: CheckedContinuation<Void, Never>?
    private var hasEntered = false

    func enter() async {
        hasEntered = true
        inside?.resume()
        inside = nil
        await withCheckedContinuation { waiting = $0 }
    }

    func entered() async {
        if hasEntered { return }
        await withCheckedContinuation { inside = $0 }
    }

    func release() {
        waiting?.resume()
        waiting = nil
    }
}

/// A pairing restored after a reinstall raises the resume floor past Tracking.
@Suite struct OnboardingTrackingResumeTests {
    private let reinstalled = OnboardingFacts(locationAnswered: false, paired: true)

    @Test func aRestoredPairingResumesTheSavedTrackingPage() {
        var state = OnboardingFlowState(saved: nil, facts: reinstalled)
        #expect(state.page == .privacy)
        state.advance()
        #expect(state.saved == .init(page: .tracking, hubDeferred: false))
        let relaunched = OnboardingFlowState(saved: state.saved, facts: reinstalled)
        #expect(relaunched.page == .tracking && !relaunched.trackingPassed)
    }

    @Test func aRestoredPairingStillShowsPrivacyBeforeTrackingWasReached() {
        for page in [OnboardingPageID.privacy, .hubSetup, .connectionTest] {
            let saved = OnboardingFlowState.Saved(page: page, hubDeferred: false)
            #expect(OnboardingFlowState(saved: saved, facts: reinstalled).page == .privacy, "\(page)")
        }
    }
}

/// Text the GPX reader does not need never stops a file from being read, whether its tracks are prefixed or not.
@Suite struct GPXLongTextTests {
    /// 8 MB of `<` in CDATA, then one track under `prefix`.
    private func file(trackPrefix prefix: String) -> Data {
        let block = "<![CDATA[" + String(repeating: "<", count: 1_000_000) + "]]>"
        return Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="synthetic" xmlns="http://www.topografix.com/GPX/1/1"
          xmlns:g="http://www.topografix.com/GPX/1/1" xmlns:vendor="urn:synthetic:vendor">
        <metadata><desc>\(String(repeating: block, count: 8))</desc></metadata>
        <\(prefix)trk><\(prefix)trkseg>
        <\(prefix)trkpt lat="10" lon="20"><time>2026-03-01T12:00:00Z</time></\(prefix)trkpt>
        <\(prefix)trkpt lat="10.001" lon="20"><time>2026-03-01T12:01:00Z</time></\(prefix)trkpt>
        </\(prefix)trkseg></\(prefix)trk>
        </gpx>
        """.utf8)
    }

    @Test func anUnprefixedTrackAfterLongTextIsRead() throws {
        let tracks = try GPXImporter.parse(file(trackPrefix: ""), utcOffsetMinutes: { _ in 0 })
        #expect(tracks.map(\.count) == [2])
    }

    @Test func aPrefixedTrackAfterLongTextIsRead() throws {
        let tracks = try GPXImporter.parse(file(trackPrefix: "g:"), utcOffsetMinutes: { _ in 0 })
        #expect(tracks.map(\.count) == [2])
    }
}
