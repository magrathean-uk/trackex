import Foundation
import Synchronization
import Testing
import TrackexCore
import TrackexWatchSync
@testable import Trackex

/// Counts its days reads. Everything else fails as not paired.
private final class CountingHub: HubAPI, Sendable {
    private let count = Mutex(0)

    var reads: Int { count.withLock { $0 } }

    func pairingState() async -> PairingState { .unpaired }
    func days(from start: LocalDay, to end: LocalDay, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<DaysPage> {
        count.withLock { $0 += 1 }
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

@Suite @MainActor struct SettingsStatusTests {
    private func check(_ hub: CountingHub) -> ConnectionTest {
        ConnectionTest(hub: hub, pace: .zero, localNetworkDenied: { false }, sleep: { _ in })
    }

    /// The page's task: it runs on every appearance.
    private func appear(_ request: inout ConnectionTestRequest) async {
        await request.take()?.run()
    }

    @Test func aConnectionTestRunsOnceForEachPress() async {
        let hub = CountingHub()
        var request = ConnectionTestRequest()
        await appear(&request)
        #expect(hub.reads == 0)
        request.press(check(hub))
        for _ in 1...3 { await appear(&request) }
        #expect(hub.reads == 1 && request.test?.phase == .passed)
        request.press(check(hub))
        for _ in 1...3 { await appear(&request) }
        #expect(hub.reads == 2)
    }

    @Test func aClearedConnectionTestIsNotRun() async {
        let hub = CountingHub()
        var request = ConnectionTestRequest()
        request.press(check(hub))
        request.clear()
        await appear(&request)
        #expect(hub.reads == 0 && request.test == nil)
    }

    @Test func sendingTheLastHeldItemShowsItsResultToThatVisitOnly() {
        var visit = SendAgainVisit()
        var state = SendAgainState.idle
        visit.press()
        state = .sending
        #expect(visit.message(state) != nil)
        // The last item moved: nothing is held any more, and the result still has words.
        state = .finished(SendAgainState.result(moved: 1, after: OutboxStatus()))
        #expect(visit.message(state) == state.message && state.message != nil)
        visit.leave(&state)
        #expect(state == .idle && visit.message(state) == nil)
    }

    @Test func aResultThatArrivesAfterTheVisitIsNotShownLater() {
        var visit = SendAgainVisit()
        var state = SendAgainState.sending
        visit.press()
        visit.leave(&state)
        #expect(state == .sending && visit.message(state) != nil, "a running send still shows")
        state = .finished(.accepted)
        #expect(visit.message(state) == nil)
    }

    @Test func theWatchRowStartsAgainWhenTheClockOrAReportsTimeChanges() {
        let heard = Date(timeIntervalSince1970: 1_800_000_000)
        func showing(heard: Date, clockChanges: Int) -> WatchSummaryRow.Showing {
            let status = WatchPhoneStatus(state: .full, lastReport: heard, lastHeard: heard, lastSeq: 0, ackedSeq: nil)
            return .init(status: status, isActive: true, clockChanges: clockChanges)
        }
        let before = showing(heard: heard, clockChanges: 0)
        #expect(before == showing(heard: heard, clockChanges: 0))
        #expect(before != showing(heard: heard, clockChanges: 1))
        #expect(before != showing(heard: heard.addingTimeInterval(1), clockChanges: 0))
    }
}
