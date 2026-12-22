import Foundation
import Synchronization
import TrackexCore
import TrackexHubClient

/// The real `HubClient` with hooks around ingest and deletion, so a scenario can stop the hub, lose a
/// reply or hold a request in flight at an exact point. Every request still goes to the real hub.
final class ScriptedHub: HubAPI, Sendable {
    typealias IngestHook = @Sendable (_ call: Int, _ points: [Point]) async throws -> Void
    typealias DeleteHook = @Sendable (_ target: DeletionTarget) async throws -> Void

    struct Hooks: Sendable {
        var beforeIngest: IngestHook?
        var afterIngest: IngestHook?
        var beforeDelete: DeleteHook?
        var afterDelete: DeleteHook?
    }

    private struct State {
        var hooks = Hooks()
        var ingestCalls = 0
        var deleteReplies = 0
        var errors: [HubError] = []
        var payloads: [[Point]] = []
    }

    let real: HubClient
    private let state = Mutex(State())

    init(real: HubClient) { self.real = real }

    func setHooks(_ hooks: Hooks) { state.withLock { $0.hooks = hooks } }
    var ingestCalls: Int { state.withLock { $0.ingestCalls } }
    var deleteReplies: Int { state.withLock { $0.deleteReplies } }
    var errors: [HubError] { state.withLock { $0.errors } }
    var payloads: [[Point]] { state.withLock { $0.payloads } }

    private func recording<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as HubError {
            state.withLock { $0.errors.append(error) }
            throw error
        }
    }

    func ingest(_ points: [Point], identity: UploadIdentity) async throws {
        try await ingest(points, identity: identity, watchPrivacyGaps: [])
    }

    func ingest(_ points: [Point], identity: UploadIdentity, watchPrivacyGaps: [WatchPrivacyGap]) async throws {
        let (call, hooks) = state.withLock { s in
            s.ingestCalls += 1
            s.payloads.append(points)
            return (s.ingestCalls, s.hooks)
        }
        try await hooks.beforeIngest?(call, points)
        try await recording {
            try await real.ingest(points, identity: identity, watchPrivacyGaps: watchPrivacyGaps)
        }
        try await hooks.afterIngest?(call, points)
    }

    func deleteDay(_ date: LocalDay) async throws -> Int {
        try await deleting(.day(date)) { try await real.deleteDay(date) }
    }

    func deleteArea(_ circle: ZoneCircle) async throws -> Int {
        try await deleting(.area(circle)) { try await real.deleteArea(circle) }
    }

    func deleteKeys(source: PointSource, run: String, timestamps: [Date]) async throws -> DeleteKeysReply {
        try await recording { try await real.deleteKeys(source: source, run: run, timestamps: timestamps) }
    }

    private func deleting(_ target: DeletionTarget, _ send: () async throws -> Int) async throws -> Int {
        let hooks = state.withLock { $0.hooks }
        try await hooks.beforeDelete?(target)
        let deleted = try await recording(send)
        state.withLock { $0.deleteReplies += 1 }
        try await hooks.afterDelete?(target)
        return deleted
    }

    func pairingState() async -> PairingState { await real.pairingState() }
    func pair(_ invitation: HubInvitation, deviceName: String) async throws -> HubCredential {
        try await real.pair(invitation, deviceName: deviceName)
    }
    func rotate() async throws -> HubCredential { try await real.rotate() }
    func revoke() async throws { try await real.revoke() }
    func days(from start: LocalDay, to end: LocalDay, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<DaysPage> {
        try await real.days(from: start, to: end, cursor: cursor, ifNoneMatch: ifNoneMatch)
    }
    func day(_ date: LocalDay, cursor: String?, ifNoneMatch: String?) async throws -> HubResult<DayDetailPage> {
        try await real.day(date, cursor: cursor, ifNoneMatch: ifNoneMatch)
    }
    func tracks(period: TrackPeriod, level: Int, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<TracksPage> {
        try await real.tracks(period: period, level: level, cursor: cursor, ifNoneMatch: ifNoneMatch)
    }
}

/// A one-shot gate a hook waits on until the scenario opens it.
final class Gate: Sendable {
    private struct State {
        var open = false
        var reached = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    var reached: Bool { state.withLock { $0.reached } }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { s -> Bool in
                s.reached = true
                if s.open { return true }
                s.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            s.open = true
            defer { s.waiters = [] }
            return s.waiters
        }
        waiters.forEach { $0.resume() }
    }

    /// Waits until a hook reached the gate, at most `seconds`.
    func untilReached(seconds: Double) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !reached {
            guard Date() < deadline else { throw E2EFailure("no request reached the gate within \(seconds) s") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
