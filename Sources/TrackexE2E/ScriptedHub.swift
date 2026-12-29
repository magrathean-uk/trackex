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

/// `GET /v1/days` answered from synthetic pages, with no network; every other request is refused.
private struct ReplayHub: HubAPI {
    let pages: [[DaySummary]]

    func days(from start: LocalDay, to end: LocalDay, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<DaysPage> {
        let index = cursor.flatMap(Int.init) ?? 0
        let next = index + 1 < pages.count ? String(index + 1) : nil
        return .fresh(DaysPage(days: index < pages.count ? pages[index] : [], cursor: next), etag: nil)
    }

    func pairingState() async -> PairingState { .unpaired }
    func pair(_ invitation: HubInvitation, deviceName: String) async throws -> HubCredential { throw HubError.notPaired }
    func rotate() async throws -> HubCredential { throw HubError.notPaired }
    func revoke() async throws { throw HubError.notPaired }
    func ingest(_ points: [Point], identity: UploadIdentity) async throws { throw HubError.notPaired }
    func day(_ date: LocalDay, cursor: String?, ifNoneMatch: String?) async throws -> HubResult<DayDetailPage> {
        throw HubError.notPaired
    }
    func tracks(period: TrackPeriod, level: Int, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<TracksPage> {
        throw HubError.notPaired
    }
    func deleteDay(_ date: LocalDay) async throws -> Int { throw HubError.notPaired }
    func deleteArea(_ circle: ZoneCircle) async throws -> Int { throw HubError.notPaired }
    func deleteKeys(source: PointSource, run: String, timestamps: [Date]) async throws -> DeleteKeysReply {
        throw HubError.notPaired
    }
}

/// Runs `hubDayCounts` over the pages of a file, `[[{"date","point_count"}]]`, and prints `date count` lines.
func replayDays(_ file: URL) async throws {
    struct Entry: Decodable {
        let date: String
        let pointCount: Int
        enum CodingKeys: String, CodingKey { case date, pointCount = "point_count" }
    }
    let pages = try JSONDecoder().decode([[Entry]].self, from: Data(contentsOf: file)).map { page in
        try page.map { entry in
            guard let date = LocalDay(entry.date) else { throw UsageError("invalid date in the pages file") }
            return DaySummary(date: date, distanceMetres: 0, durationSeconds: 0, maxSpeed: nil,
                              pointCount: entry.pointCount)
        }
    }
    for (day, count) in try await hubDayCounts(ReplayHub(pages: pages)).sorted(by: { $0.key < $1.key }) {
        print("\(day) \(count)")
    }
}

/// Runs `dayVerdict` over synthetic geometry, `{"points":[[lat,lon]],"lines":[[[lat,lon]]]}`, with the same lines
/// at every level.
func replayVerdict(zonesFile: URL, input: URL) throws {
    struct Geometry: Decodable {
        let points: [[Double]]
        let lines: [[[Double]]]
    }
    let zones = try loadZones(zonesFile)
    let geometry = try JSONDecoder().decode(Geometry.self, from: Data(contentsOf: input))
    func coordinate(_ pair: [Double]) throws -> Coordinate {
        guard pair.count == 2 else { throw UsageError("a position is [lat, lon]") }
        return Coordinate(latitude: pair[0], longitude: pair[1])
    }
    let points = try geometry.points.enumerated().map { index, pair in
        Track.point(day: 0, index: index, step: 30, at: try coordinate(pair))
    }
    let lines = try geometry.lines.map {
        TrackLine(coordinates: try $0.map(coordinate), source: .phone, meanSpeed: 1, visits: 1)
    }
    let levels: [(level: Int, lines: [TrackLine]?)] = (0...3).map { ($0, lines) }
    print(try dayVerdict(day: LocalDay("2026-06-01")!, points: points, zones: zones, levels: levels))
}
