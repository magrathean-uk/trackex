// swiftlint:disable file_length
import Foundation
import Synchronization
import Testing
import TrackexCore
@testable import TrackexHubClient
import TrackexStore

/// 2026-03-01T12:00:00Z.
let outboxNoon: TimeInterval = 1_772_366_400
let outboxDay1 = LocalDay("2026-03-01")!
let outboxDay2 = LocalDay("2026-03-02")!
let outboxDeviceID = "7A1E4C2B-0D9F-4B3A-8E61-5C2D3B4A1F00"

/// Synthetic positions in open ocean, far from any real place.
private let baseLat = 10.0
private let baseLon = -30.0

func outboxNorth(_ metres: Double) -> Double { baseLat + metres / Contract.earthRadiusMetres * 180 / .pi }

/// A track walking north from `start` seconds after noon on day 1, one point every 10 s and 15 m.
func outboxTrack(from start: TimeInterval, count: Int, startMetres: Double = 0) -> [Point] {
    (0..<count).map { index in
        Point(
            timestamp: Date(timeIntervalSince1970: outboxNoon + start + Double(index) * 10), utcOffsetMinutes: 0,
            latitude: outboxNorth(startMetres + Double(index) * 15), longitude: baseLon, altitude: 100,
            horizontalAccuracy: 5, speed: 1.5, course: 0, source: .phone, event: nil)
    }
}

/// The idempotency key of interface 2.
struct HubKey: Hashable, Sendable {
    let device: String
    let timestamp: Date
    let source: PointSource

    /// As on the hub, an import is keyed under `import` whatever device sent it (DEC-054).
    init(_ point: Point, device: String = outboxDeviceID) {
        self.device = point.source.isImport ? Contract.importDeviceID : device
        timestamp = point.timestamp
        source = point.source
    }
}

/// An import key as the hub's delete-keys names it: milliseconds and source (device `import`).
struct UndoneKey: Hashable, Sendable {
    let milliseconds: Int64
    let source: PointSource

    init(_ timestamp: Date, _ source: PointSource) {
        milliseconds = Int64((timestamp.timeIntervalSince1970 * 1000).rounded())
        self.source = source
    }
}

struct SimulatedCrash: Error {}

/// A scripted `HubAPI` that stores ingested points idempotently by key and deletes them by day or
/// area, as the hub does. Replies are scripted per call, oldest first; an empty script replies with
/// success. `hold()` makes the next call wait for `release()` after it was received.
actor ScriptedHub: HubAPI {
    enum Reply: Sendable {
        case success
        case fail(HubError)
        /// `HubError.unreachable` with the transport error `HubTransport` would have recorded behind it.
        case unreachableBecause(URLError)
        /// No reply until the call is cancelled, which it then throws (a send cut off by a suspension).
        case waitForCancellation
        /// The hub applies the request, then the reply never reaches the phone.
        case applyThenLose
        case applyThenReject
        /// The hub has read the whole request but commits it only at `landLate()`; the phone's wait ends as unreachable
        /// first (#91).
        case landLater
    }

    enum Call: Sendable, Hashable {
        case ingest(Int)
        case deleteDay(LocalDay)
        case deleteArea(ZoneCircle)
        /// An import undo: its source and how many keys it named.
        case deleteKeys(PointSource, Int)
    }

    private var recoveryStatus: HubHistoryStatus = .legacy
    private var recoveryError: HubError?
    private var recoveryKnown = false
    private var cachedAcceptance: HubInputAcceptance?
    func setCachedAcceptance(_ position: HubRecoveryPosition) {
        cachedAcceptance = HubInputAcceptance(position: position)
    }
    func setAcceptance(_ acceptance: HubInputAcceptance) { cachedAcceptance = acceptance }
    func inputAcceptance() async -> HubInputAcceptance? { cachedAcceptance }

    private var recoveryReceipts: [String: HubDeletionReceipt] = [:]
    private var recoveryInputReceipts: [String: HubInputReceipt] = [:]
    private(set) var deletionBindings: [HubRecoveryMutation] = []
    private(set) var deletionOwnOperations: [[String]] = []
    private(set) var inputBindings: [HubRecoveryMutation] = []
    private(set) var inputReceiptQueries: [String] = []

    func setRecovery(_ status: HubHistoryStatus, known: Bool = true) {
        recoveryStatus = status
        recoveryKnown = known
        recoveryError = nil
    }

    func setRecoveryError(_ error: HubError, known: Bool = false) {
        recoveryError = error
        recoveryKnown = known
    }

    func historyStatus() async throws -> HubHistoryStatus {
        if let recoveryError { throw recoveryError }
        return recoveryStatus
    }

    func managedHistoryKnown() async -> Bool { recoveryKnown }

    func deletionReceipt(_ operationID: String, at expected: HubRecoveryPosition) async throws -> HubDeletionReceipt? {
        recoveryReceipts[operationID]
    }

    func inputReceipt(_ operationID: String, at expected: HubRecoveryPosition) async throws -> HubInputReceipt? {
        inputReceiptQueries.append(operationID)
        return recoveryInputReceipts[operationID]
    }

    private var replies: [Reply] = []
    private(set) var calls: [Call] = []
    private(set) var submittedWatchPrivacyGaps: [[WatchPrivacyGap]] = []
    private(set) var stored: [HubKey: Point] = [:]
    private var laterInputs: [HubKey: (revision: UInt64, operationID: String)] = [:]

    func addLaterInput(_ point: Point, operationID: String, revision: UInt64) {
        let key = HubKey(point, device: "another-device")
        stored[key] = point
        laterInputs[key] = (revision, operationID)
    }
    /// Keys an import undo named (milliseconds, source): never stored again, as on the hub.
    private(set) var undoneKeys: Set<UndoneKey> = []
    /// Features received that the hub already held (a resent batch).
    private(set) var repeatedFeatures = 0
    /// Points the hub refuses as invalid: an ingest holding any of them is refused whole, as the hub does
    /// (all or nothing), and stores nothing.
    private var refused: Set<HubKey> = []
    private var refuseEverything = false
    /// Ingests read but not yet committed (`Reply.landLater`).
    private var late: [([Point], UploadIdentity)] = []
    private var holdNext = false
    private var held: CheckedContinuation<Void, Never>?
    private var holdWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    var holdWaiterCount: Int { holdWaiters.count }

    func script(_ replies: Reply...) {
        self.replies += replies
    }

    func refuse(_ points: [Point]) {
        refused.formUnion(points.map { HubKey($0) })
    }

    func refuseEverything(_ value: Bool = true) {
        refuseEverything = value
    }

    func stopRefusing() {
        refused = []
        refuseEverything = false
    }

    func hold() {
        holdNext = true
    }

    /// Lets the held request go. Before any request arrived, it disarms the hold.
    func release() {
        holdNext = false
        held?.resume()
        held = nil
    }

    private func receive(_ call: Call) async -> Reply {
        calls.append(call)
        if holdNext {
            holdNext = false
            await withCheckedContinuation { continuation in
                held = continuation
                for waiter in holdWaiters.values { waiter.resume() }
                holdWaiters = [:]
            }
        }
        return replies.isEmpty ? .success : replies.removeFirst()
    }

    func ingest(_ points: [Point], identity: UploadIdentity) async throws {
        let reply = await receive(.ingest(points.count))
        if case .fail(let error) = reply { throw error }
        if case .waitForCancellation = reply { try await Task.sleep(for: .seconds(600)) }
        if case .landLater = reply {
            late.append((points, identity))
            throw HubError.unreachable
        }
        if case .unreachableBecause(let cause) = reply {
            HubFailureCause.current?.record(cause)
            throw HubError.unreachable
        }
        if refuseEverything || points.contains(where: { refused.contains(HubKey($0, device: identity.deviceID(for: $0))) }) {
            throw HubError.rejected(status: 400, code: "invalid_body", message: "refused")
        }
        admit(points, identity: identity)
        if case .applyThenLose = reply { throw SimulatedCrash() }
    }

    func ingest(_ points: [Point], identity: UploadIdentity, watchPrivacyGaps: [WatchPrivacyGap]) async throws {
        submittedWatchPrivacyGaps.append(watchPrivacyGaps)
        let binding = HubRecoveryMutation.current
        if let binding { inputBindings.append(binding) }
        do {
            try await ingest(points, identity: identity)
        } catch is SimulatedCrash {
            if let binding { recoveryInputReceipts[binding.operationID] = try syntheticInputReceipt(binding, count: points.count) }
            throw SimulatedCrash()
        }
        if let binding { recoveryInputReceipts[binding.operationID] = try syntheticInputReceipt(binding, count: points.count) }
    }

    func deleteDay(_ date: LocalDay) async throws -> Int { try await deleteDay(date, before: nil) }

    func deleteArea(_ circle: ZoneCircle) async throws -> Int { try await deleteArea(circle, before: nil) }

    func deleteDay(_ date: LocalDay, before: Date?) async throws -> Int {
        try await delete(.deleteDay(date), before: before) { $0.day == date }
    }

    func deleteArea(_ circle: ZoneCircle, before: Date?) async throws -> Int {
        let set = ZoneSet(circles: [circle])
        return try await delete(.deleteArea(circle), before: before) { set.contains($0) }
    }

    /// The `Trackex-Store-Mark` a delete reply carries; nil is a hub that sends none. `setStored` restores a
    /// database holding these points and no tombstones; `cutoffs` holds the `before_ms` of every delete received,
    /// nil when it had none.
    private var storeMark: HubStoreMark?
    private(set) var cutoffs: [Date?] = []
    func setStoreMark(_ mark: HubStoreMark?) { storeMark = mark }

    /// The hub's rule (DEC-060): a named key stored by this run is removed and tombstoned, one not stored is
    /// tombstoned, one stored by another run or without a run is kept.
    func deleteKeys(source: PointSource, run: String, timestamps: [Date]) async throws -> DeleteKeysReply {
        let reply = await receive(.deleteKeys(source, timestamps.count))
        if case .fail(let error) = reply { throw error }
        if case .managed(let current) = recoveryStatus {
            guard let binding = HubRecoveryMutation.current, binding.position.identity == current.identity,
                  binding.position.generation == current.generation, binding.position.revision <= current.revision else {
                throw HubError.rejected(status: 409, code: "history_recovery_changed", message: "changed")
            }
            deletionBindings.append(binding)
        }
        var deleted = 0
        var kept = 0
        for t in timestamps {
            let named = UndoneKey(t, source)
            // The route reaches imported points only: a live point with the same time and source is not named.
            if let key = stored.keys.first(where: {
                $0.device == Contract.importDeviceID && UndoneKey($0.timestamp, $0.source) == named
            }) {
                guard stored[key]?.importRun == run else {
                    kept += 1
                    continue
                }
                stored[key] = nil
                deleted += 1
            }
            undoneKeys.insert(named)
        }
        if case .managed(let current) = recoveryStatus, let binding = HubRecoveryMutation.current {
            try recordRecoveryDelete(binding, revision: current.revision + 1, removed: deleted,
                                     suppressed: timestamps.count - kept, kept: kept)
        }
        if case .applyThenLose = reply { throw SimulatedCrash() }
        return DeleteKeysReply(deleted: deleted, kept: kept)
    }

    /// A managed hub refuses a deletion bound to a position it has moved past, and keeps the binding it accepted.
    private func recordDeletionBinding() throws {
        guard case .managed(let current) = recoveryStatus else { return }
        guard let binding = HubRecoveryMutation.current, binding.position.identity == current.identity,
              binding.position.generation == current.generation, binding.position.revision <= current.revision else {
            throw HubError.rejected(status: 409, code: "history_recovery_changed", message: "changed")
        }
        deletionBindings.append(binding)
    }

    private func delete(_ call: Call, before: Date? = nil, matching: (Point) -> Bool) async throws -> Int {
        let reply = await receive(call)
        cutoffs.append(before)
        if case .fail(let error) = reply { throw error }
        try recordDeletionBinding()
        deletionOwnOperations.append(ManagedDeleteOperations.current)
        let binding = HubRecoveryMutation.current
        let keys = stored.filter { key, point in
            guard matching(point), before.map({ point.timestamp < $0 }) ?? true else { return false }
            guard let binding, let later = laterInputs[key], later.revision > binding.position.revision else { return true }
            return ManagedDeleteOperations.current.contains(later.operationID)
        }.map(\.key)
        for key in keys { stored[key] = nil }
        if let storeMark {
            // A delete raises the count, as on the hub.
            self.storeMark = HubStoreMark(instance: storeMark.instance, deletions: storeMark.deletions + 1)
            HubStoreMarks.current?.record(self.storeMark!)
        }
        if let binding = HubRecoveryMutation.current {
            guard case .managed(let head) = recoveryStatus else { throw HubError.malformedReply }
            try recordRecoveryDelete(binding, revision: head.revision + 1,
                                     removed: keys.count, suppressed: keys.count, kept: 0)
        }
        if case .applyThenLose = reply { throw SimulatedCrash() }
        if case .applyThenReject = reply {
            throw HubError.rejected(status: 409, code: "history_recovery_changed", message: "re-paired")
        }
        return keys.count
    }

    private func recordRecoveryDelete(
        _ binding: HubRecoveryMutation, revision: UInt64, removed: Int, suppressed: Int, kept: Int
    ) throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "recovery_id": binding.position.identity, "operation_id": binding.operationID,
            "generation": binding.position.generation, "revision": revision,
            "removed": removed, "suppressed": suppressed, "kept": kept
        ])
        recoveryReceipts[binding.operationID] = try JSONDecoder().decode(HubDeletionReceipt.self, from: data)
        recoveryStatus = .managed(.init(identity: binding.position.identity,
                                        generation: binding.position.generation, revision: revision))
    }

    var ingestCalls: Int { calls.count { if case .ingest = $0 { true } else { false } } }

    // Not used by the outbox.
    func pairingState() async -> PairingState { .unpaired }
    func pair(_ invitation: HubInvitation, deviceName: String) async throws -> HubCredential { throw HubError.notPaired }
    func rotate() async throws -> HubCredential { throw HubError.notPaired }
    func revoke() async throws { throw HubError.notPaired }
    func days(from start: LocalDay, to end: LocalDay, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<DaysPage> { throw HubError.notPaired }
    func day(_ date: LocalDay, cursor: String?, ifNoneMatch: String?) async throws -> HubResult<DayDetailPage> {
        throw HubError.notPaired
    }
    func tracks(period: TrackPeriod, level: Int, cursor: String?, ifNoneMatch: String?) async throws
        -> HubResult<TracksPage> { throw HubError.notPaired }
}

extension ScriptedHub {
    /// The one admission rule of every delivery path: an undone import key is dropped, a stored key keeps its
    /// first point.
    private func admit(_ points: [Point], identity: UploadIdentity) {
        for point in points {
            let key = HubKey(point, device: identity.deviceID(for: point))
            if key.device == Contract.importDeviceID, undoneKeys.contains(UndoneKey(point.timestamp, point.source)) {
                continue
            }
            if stored[key] == nil { stored[key] = point } else { repeatedFeatures += 1 }
        }
    }

    /// Commits every ingest held by `Reply.landLater`, as the hub would after the phone stopped waiting.
    func landLate() {
        for (points, identity) in late { admit(points, identity: identity) }
        late = []
    }

    /// What a backup of the hub's database holds: the points under their keys and the tombstones of that time.
    struct Snapshot: Sendable {
        fileprivate let stored: [HubKey: Point]
        fileprivate let undoneKeys: Set<UndoneKey>
    }

    func snapshot() -> Snapshot { Snapshot(stored: stored, undoneKeys: undoneKeys) }

    func restore(_ snapshot: Snapshot) {
        stored = snapshot.stored
        undoneKeys = snapshot.undoneKeys
    }

    func setStored(_ points: [Point]) {
        let keyed = points.map { (HubKey($0, device: $0.uploadDeviceID ?? outboxDeviceID), $0) }
        restore(Snapshot(stored: Dictionary(uniqueKeysWithValues: keyed), undoneKeys: []))
    }
}

extension ScriptedHub {
    /// Waits for a request to reach the hold. Bounded: a request that never arrives fails the test and the
    /// waiter is released instead of hanging it.
    func waitUntilHeld(timeout: Duration = .seconds(10)) async {
        if held != nil { return }
        let id = UUID()
        let timer = Task { [weak self] in
            try await Task.sleep(for: timeout)
            await self?.expireWaiter(id)
        }
        await withCheckedContinuation { holdWaiters[id] = $0 }
        timer.cancel()
    }

    private func expireWaiter(_ id: UUID) {
        guard let waiter = holdWaiters.removeValue(forKey: id) else { return }
        // With nobody left to release it, a late request must not park.
        if holdWaiters.isEmpty { holdNext = false }
        Issue.record("No request reached the hold within the time limit")
        waiter.resume()
    }
}

final class OutboxClock: Sendable {
    private let value = Mutex(Date(timeIntervalSince1970: outboxNoon + 3 * 86_400))

    var now: Date { value.withLock { $0 } }

    func advance(_ seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }

    var function: @Sendable () -> Date { { [self] in now } }
}

/// Records the automatic-retry delays the outbox asked for and never fires them, so a test drives
/// every flush itself.
final class RetryRecorder: Sendable {
    private let delays = Mutex<[TimeInterval]>([])

    var requested: [TimeInterval] { delays.withLock { $0 } }

    var sleep: @Sendable (TimeInterval) async throws -> Void {
        { [self] delay in
            delays.withLock { $0.append(delay) }
            throw CancellationError()
        }
    }
}

/// A database file in its own temporary directory, removed when the value is released.
final class OutboxDatabase {
    let directory: URL
    var path: String { directory.appendingPathComponent("trackex.sqlite").path }

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trackex-outbox-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func open() throws -> PhoneStore { try PhoneStore(path: path) }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

/// One store, hub and outbox wired as in the app, with a test clock and no automatic retry.
struct OutboxRig {
    let store: PhoneStore
    let hub: ScriptedHub
    let clock: OutboxClock
    let retries: RetryRecorder
    let outbox: StoreOutbox

    init(
        store: PhoneStore? = nil, hub: ScriptedHub = ScriptedHub(), clock: OutboxClock = OutboxClock(),
        fault: (@Sendable (OutboxStep) async throws -> Void)? = nil, diagnostics: (any DiagnosticsLog)? = nil,
        paused: @escaping @Sendable () -> Bool = { false },
        deadlines: RetryRecorder = RetryRecorder(), sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil
    ) throws {
        let store = try store ?? PhoneStore.inMemory(clock: clock.function)
        let retries = RetryRecorder()
        self.store = store
        self.hub = hub
        self.clock = clock
        self.retries = retries
        outbox = StoreOutbox(
            store: store, hub: hub, deviceID: outboxDeviceID, backoff: OutboxBackoff(initial: 5, maximum: 600),
            now: clock.function, sleep: sleep ?? retries.sleep, fault: fault, diagnostics: diagnostics,
            deadlineSleep: deadlines.sleep, paused: paused)
    }

    func commit(_ points: [Point]) async throws {
        let receipt = try await store.pointSink.commit(points, origin: .phone, endOfStream: true)
        #expect(receipt.stored == points.count)
    }

    func coordinator(flushOnDelete: Bool = false) -> OutboxDeletionCoordinator {
        OutboxDeletionCoordinator(store: store, outbox: outbox, flushOnDelete: flushOnDelete)
    }
}

/// Polls `condition` until it holds, failing the test after about five seconds.
func eventually(_ what: Comment, _ condition: () async throws -> Bool) async throws {
    for _ in 0..<500 {
        if try await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("timed out waiting: \(what)")
}
