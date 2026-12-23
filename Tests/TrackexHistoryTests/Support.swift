import Foundation
import Synchronization
import TrackexCore
import TrackexStore
@testable import TrackexHistory

/// 2026-03-01T12:00:00Z.
let noonDay1: TimeInterval = 1_772_366_400
let day1 = LocalDay("2026-03-01")!
let day2 = LocalDay("2026-03-02")!
/// The day the test deletions happen on (noon UTC).
let deletionDay = LocalDay("2026-03-05")!
let day10 = LocalDay("2026-03-10")!

/// Synthetic positions in open ocean, far from any real place.
let baseLat = 10.0
let baseLon = -30.0

func north(_ metres: Double) -> Double { baseLat + metres / Contract.earthRadiusMetres * 180 / .pi }

func coordinate(north metres: Double) -> Coordinate { Coordinate(latitude: north(metres), longitude: baseLon) }

/// Covers 200 m to 400 m north of the base point.
let deletedCircle = ZoneCircle(centre: coordinate(north: 300), radiusMetres: 100)

func noon(_ day: LocalDay) -> TimeInterval {
    noonDay1 + Double((day.day - 1) * 86_400)
}

func makePoint(_ time: TimeInterval, metresNorth: Double, source: PointSource = .phone) -> Point {
    Point(
        timestamp: Date(timeIntervalSince1970: time), utcOffsetMinutes: 0, latitude: north(metresNorth),
        longitude: baseLon, altitude: 100, horizontalAccuracy: 5, speed: 1.5, course: 0, source: source)
}

/// A walk north from the base point at noon: one point every 30 s and 30 m, 0 m to 600 m.
func walk(on day: LocalDay, count: Int = 21) -> [Point] {
    (0..<count).map { makePoint(noon(day) + Double($0) * 30, metresNorth: Double($0) * 30) }
}

func summary(_ day: LocalDay, distance: Double = 600) -> DaySummary {
    DaySummary(date: day, distanceMetres: distance, durationSeconds: 600, maxSpeed: 1.5, pointCount: 21)
}

/// One two-vertex line from 0 m to 600 m north: it crosses `deletedCircle` without a vertex inside.
func straightTrack(_ day: LocalDay) -> DayTrack {
    DayTrack(date: day, lines: [
        TrackLine(coordinates: [coordinate(north: 0), coordinate(north: 600)], source: .phone, meanSpeed: 1, visits: 1)
    ])
}

final class TestClock: Sendable {
    private let value: Mutex<Date>

    init(_ time: TimeInterval = noonDay1) { value = Mutex(Date(timeIntervalSince1970: time)) }

    var now: Date { value.withLock { $0 } }

    func set(_ time: TimeInterval) { value.withLock { $0 = Date(timeIntervalSince1970: time) } }

    func advance(_ seconds: TimeInterval = 1) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }

    var function: @Sendable () -> Date { { [self] in now } }
}

/// A cache directory in its own temporary folder, removed when the value is released.
final class TempDirectory: Sendable {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trackex-history-tests-\(UUID().uuidString)", isDirectory: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// One scripted reply page: the cursor it answers, its items, the next cursor and its tag.
struct Scripted<Item: Sendable>: Sendable {
    var cursor: String?
    var items: [Item]
    var next: String?
    var etag: String

    init(_ cursor: String?, _ items: [Item], _ next: String?, _ etag: String) {
        self.cursor = cursor
        self.items = items
        self.next = next
        self.etag = etag
    }
}

/// A scripted `HubAPI`: history pages by query and cursor, each with a strong tag; a matching
/// `If-None-Match` gets `.notModified`. It logs every history request and can park replies.
actor ScriptedHub: HubAPI {
    struct Request: Sendable, Hashable {
        var route: String
        var cursor: String?
        var ifNoneMatch: String?
    }

    enum Failure: Sendable { case unreachable, server, unauthorized, pinMismatch, notPaired, malformed, recoveryHeld }

    var failure: Failure?
    /// The `Trackex-Store-Mark` every history reply carries; nil is an older hub that sends none.
    private var storeMark: HubStoreMark?
    private var paired = false
    private var managedHistory = false
    private var position: HubRecoveryPosition?
    private(set) var requests: [Request] = []
    private(set) var observedRecoveryPositions: [HubRecoveryPosition] = []
    private var days: [String?: (page: DaysPage, etag: String)] = [:]
    private var details: [LocalDay: [String?: (page: DayDetailPage, etag: String)]] = [:]
    private var tracks: [String: [String?: (page: TracksPage, etag: String)]] = [:]
    /// Cursors answered with 400 `invalid_cursor`, once each.
    private var rejectOnce: Set<String> = []
    private var rejectAlways: Set<String> = []
    private var holding = false
    private var stalling = false
    private var delays: [String: Duration] = [:]
    private var notModifiedAlways = false
    private var silent = false
    private var parked: [CheckedContinuation<Void, Never>] = []
    private var parkWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    /// Moves the managed revision on before each first page is answered, as an upload landing during every read.
    private var landsUploads = false
    /// Continuation cursors answered with 409 `history_recovery_changed`, with how many times each.
    private var refusedContinuations: [String: Int] = [:]
    /// Status checks still to pass before `pendingDeletion` lands (another phone deleting history), with the days
    /// the hub serves after it.
    private var statusChecksBeforeDeletion = 0
    private var pendingDeletion: [Scripted<DaySummary>]?

    private let onPairingRead: @Sendable () async -> Void

    init(onPairingRead: @escaping @Sendable () async -> Void = {}) {
        self.onPairingRead = onPairingRead
    }

    // MARK: Scripting

    func setFailure(_ failure: Failure?) { self.failure = failure }
    func setPaired(_ paired: Bool) { self.paired = paired }
    func setStoreMark(_ mark: HubStoreMark?) { storeMark = mark }
    func markManagedHistoryKnown() { managedHistory = true }
    func managedHistoryKnown() async -> Bool { managedHistory }
    func setRecoveryPosition(_ position: HubRecoveryPosition) {
        managedHistory = true
        self.position = position
    }
    func historyStatus() async throws -> HubHistoryStatus {
        if let deleted = pendingDeletion {
            if statusChecksBeforeDeletion == 0, let current = position {
                pendingDeletion = nil
                setDays(deleted)
                position = HubRecoveryPosition(identity: current.identity, generation: current.generation, revision: current.revision + 1)
            } else {
                statusChecksBeforeDeletion -= 1
            }
        }
        return position.map(HubHistoryStatus.managed) ?? .legacy
    }

    /// Another phone's deletion lands (revision on, `days` served from then) just before status check `after + 1`.
    func landADeletion(beforeStatusCheck after: Int, leaving days: [Scripted<DaySummary>]) {
        statusChecksBeforeDeletion = after
        pendingDeletion = days
    }

    func setDays(_ pages: [Scripted<DaySummary>]) {
        days = Dictionary(uniqueKeysWithValues: pages.map { ($0.cursor, (DaysPage(days: $0.items, cursor: $0.next), $0.etag)) })
    }

    func setDay(_ date: LocalDay, _ pages: [Scripted<Point>]) {
        details[date] = Dictionary(uniqueKeysWithValues: pages.map {
            ($0.cursor, (DayDetailPage(date: date, points: $0.items, cursor: $0.next), $0.etag))
        })
    }

    /// `partial` scripts the hub's over-budget reply: `TracksPage.partial`, and no tag when `etag` is empty.
    func setTracks(_ period: TrackPeriod, level: Int, _ pages: [Scripted<DayTrack>], partial: Bool = false) {
        tracks[Self.trackKey(period, level)] = Dictionary(uniqueKeysWithValues: pages.map {
            ($0.cursor, (TracksPage(period: period, level: level, days: $0.items, cursor: $0.next, partial: partial), $0.etag))
        })
    }

    func rejectCursor(_ cursor: String, always: Bool = false) {
        if always { rejectAlways.insert(cursor) } else { rejectOnce.insert(cursor) }
    }

    func clearRequests() { requests = [] }

    func landAnUploadOnEveryFirstPage() { landsUploads = true }

    func refuseContinuation(_ cursor: String, times: Int) { refusedContinuations[cursor] = times }

    /// Answers 304 even without a matching `If-None-Match`, as a broken hub would.
    func answerNotModifiedAlways() { notModifiedAlways = true }

    /// Parks every history reply until `release()`, so a test can act while requests are out.
    func hold() { holding = true }

    /// Makes every history reply wait (cancellably) for a minute, as a hub behind a dead tunnel does.
    func stall() { stalling = true }

    /// Makes requests reach no hub: nothing connects, so none counts as contact (a dead network that
    /// never fails fast).
    func goSilent() { silent = true }

    /// Delays (cancellably) every reply to `cursor` (nil for the first page) by `delay`.
    func delayReplies(to cursor: String?, by delay: Duration) { delays[cursor ?? ""] = delay }

    /// Stops parking new replies; those already parked wait for `release()`.
    func pass() { holding = false }

    func waitUntilParked(_ count: Int) async {
        if parked.count >= count { return }
        await withCheckedContinuation { parkWaiters.append((count, $0)) }
    }

    func release() {
        holding = false
        parked.forEach { $0.resume() }
        parked = []
    }

    static func trackKey(_ period: TrackPeriod, _ level: Int) -> String {
        "\(period.query.period)-\(period.query.at ?? "")-\(level)"
    }

    // MARK: HubAPI

    func days(from start: LocalDay, to end: LocalDay, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<DaysPage> {
        if let expected = HubRecoveryRead.position { observedRecoveryPositions.append(expected) }
        return try await answer("days", days, cursor: cursor, ifNoneMatch: ifNoneMatch)
    }

    func day(_ date: LocalDay, cursor: String?, ifNoneMatch: String?) async throws -> HubResult<DayDetailPage> {
        let empty: [String?: (page: DayDetailPage, etag: String)] = [nil: (DayDetailPage(date: date, points: [], cursor: nil), "empty")]
        return try await answer("day \(date)", details[date] ?? empty, cursor: cursor, ifNoneMatch: ifNoneMatch)
    }

    func tracks(period: TrackPeriod, level: Int, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<TracksPage> {
        let key = Self.trackKey(period, level)
        return try await answer("tracks \(key)", tracks[key] ?? [:], cursor: cursor, ifNoneMatch: ifNoneMatch)
    }

    private func throwFailure() throws {
        switch failure {
        case .unauthorized: throw HubError.unauthorized
        case .pinMismatch: throw HubError.pinMismatch
        case .notPaired: throw HubError.notPaired
        case .malformed: throw HubError.malformedReply
        case .unreachable: throw HubError.unreachable
        case .server: throw HubError.server(status: 503, code: "not_ready")
        case .recoveryHeld: throw HubError.server(status: 503, code: "history_unavailable")
        case nil: break
        }
    }

    private func answer<Page: Sendable>(
        _ route: String, _ script: [String?: (page: Page, etag: String)], cursor: String?, ifNoneMatch: String?
    ) async throws -> HubResult<Page> {
        requests.append(Request(route: route, cursor: cursor, ifNoneMatch: ifNoneMatch))
        if !silent { HubReach.current?.markReached() }
        if holding {
            await withCheckedContinuation { continuation in
                parked.append(continuation)
                let ready = parkWaiters.filter { parked.count >= $0.count }
                parkWaiters.removeAll { parked.count >= $0.count }
                ready.forEach { $0.continuation.resume() }
            }
        }
        if stalling { try await Task.sleep(for: .seconds(60)) }
        if let delay = delays[cursor ?? ""] { try await Task.sleep(for: delay) }
        try throwFailure()
        if let storeMark { HubStoreMarks.current?.record(storeMark) }
        if cursor == nil { try serveAtHead() }
        if let cursor, let left = refusedContinuations[cursor], left > 0 {
            refusedContinuations[cursor] = left - 1
            throw HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
        }
        if let cursor, rejectAlways.contains(cursor) || rejectOnce.remove(cursor) != nil {
            throw HubError.rejected(status: 400, code: "invalid_cursor", message: "cursor not issued for this query")
        }
        guard let reply = script[cursor] else {
            throw HubError.rejected(status: 400, code: "invalid_cursor", message: "unknown cursor")
        }
        if notModifiedAlways || reply.etag == ifNoneMatch { return .notModified }
        return .fresh(reply.page, etag: reply.etag.isEmpty ? nil : reply.etag)
    }

    /// A fresh page is served at the head, after any upload landing with it; like `HubClient`, another recovery is
    /// refused and the head recorded.
    private func serveAtHead() throws {
        if landsUploads, let current = position {
            position = HubRecoveryPosition(identity: current.identity, generation: current.generation, revision: current.revision + 1)
        }
        guard let position else { return }
        if let expected = HubRecoveryRead.position, !expected.admitsFreshRead(servedAt: position) {
            throw HubError.rejected(status: 409, code: "history_recovery_changed", message: "history recovery changed")
        }
        HubRecoveryRead.served?.record(position)
    }

    // MARK: Not used by history

    func pairingState() async -> PairingState {
        await onPairingRead()
        guard paired else { return .unpaired }
        return .paired(HubCredential(
            hubURL: URL(string: "https://hub.example")!, tlsPin: "fixture", deviceID: UUID(),
            expiresAt: Date(timeIntervalSince1970: noonDay1 + 86_400)))
    }
    func pair(_ invitation: HubInvitation, deviceName: String) async throws -> HubCredential { throw HubError.notPaired }
    func rotate() async throws -> HubCredential { throw HubError.notPaired }
    func revoke() async throws { throw HubError.notPaired }
    func ingest(_ points: [Point], identity: UploadIdentity) async throws { throw HubError.notPaired }
    func deleteDay(_ date: LocalDay) async throws -> Int { throw HubError.notPaired }
    func deleteArea(_ circle: ZoneCircle) async throws -> Int { throw HubError.notPaired }
    func deleteKeys(source: PointSource, run: String, timestamps: [Date]) async throws -> DeleteKeysReply {
        throw HubError.notPaired
    }
}

/// A history store over a scripted hub, an in-memory phone store and a temporary cache directory.
struct Rig {
    let clock: TestClock
    let hub: ScriptedHub
    let store: PhoneStore
    let directory: TempDirectory
    let history: HistoryStore
    let cacheDeadline: Duration

    init(clock: TestClock = TestClock(), cacheDeadline: Duration = .seconds(3), outbox: (any Outbox)? = nil) throws {
        self.clock = clock
        hub = ScriptedHub()
        store = try PhoneStore.inMemory(clock: clock.function)
        directory = TempDirectory()
        self.cacheDeadline = cacheDeadline
        history = HistoryStore(
            hub: hub, store: store, cacheDirectory: directory.url, clock: clock.function, cacheDeadline: cacheDeadline,
            outbox: outbox)
    }

    /// A second history store over the same hub, phone store and cache directory (a relaunch).
    func relaunched() -> HistoryStore {
        HistoryStore(
            hub: hub, store: store, cacheDirectory: directory.url, clock: clock.function, cacheDeadline: cacheDeadline)
    }
}

/// True when no coordinate lies inside the circle by more than a rounding margin (cut points sit on the rim).
func clear(of circle: ZoneCircle, _ coordinates: [Coordinate]) -> Bool {
    let set = ZoneSet(circles: [circle])
    return coordinates.allSatisfy { (set.distanceToEdge($0) ?? 0) > -0.001 }
}

/// An outbox that only counts the flushes it is asked for.
final class FlushCounter: Outbox {
    private let count = Mutex(0)
    var flushes: Int { count.withLock { $0 } }
    func flush() async { count.withLock { $0 += 1 } }
    func status() async throws -> OutboxStatus { OutboxStatus() }
    func statusUpdates() -> AsyncStream<OutboxStatus> { AsyncStream { $0.finish() } }
}
